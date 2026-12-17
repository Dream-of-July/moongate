import AVFoundation
import MoongateCore
import SwiftUI

/// The large picture at the top of the home page and of a video's page, and
/// what stands on it: the title, one line of facts and the buttons. Both
/// pages draw this one, so the two can no longer drift apart (12-16).
///
/// The picture carries on, mirrored and blurred, under the sidebar and the
/// toolbar. A dark layer from the leading edge lies under the words, and the
/// picture fades into the window at the bottom. Both are drawn with the
/// picture, before it is extended, so the part under the sidebar matches the
/// part beside it. The app is always dark (12-16 D2), so nothing
/// here sets its own appearance; the words are white because they stand on
/// a picture.
struct HeroBanner<Actions: View, Accessory: View>: View {
    let card: ItemCard
    /// The subtitles' language, from the video's record (`DetailWording.subtitles`).
    let subtitles: String?
    let height: CGFloat
    /// The home page's silent video over the picture, when it plays.
    var preview: HeroVideoPreview? = nil
    /// The buttons, or what stands in their place on a video's page.
    @ViewBuilder let actions: () -> Actions
    /// At the bottom trailing edge, in the words' row: the home page's dots and Next.
    @ViewBuilder let accessory: () -> Accessory
    @State private var facts = HeroFileFacts()
    @State private var detailsHeight: CGFloat = 0
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @EnvironmentObject private var localizer: Localizer

    /// Reduce Transparency or Increase Contrast: a solid backing behind the words.
    private var needsSolidBacking: Bool { reduceTransparency || contrast == .increased }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            // A frame from the video itself (TV2); a new video, a new picture.
            HeroPicture(
                coverURL: card.coverURL, videoFileURL: card.videoFileURL,
                bottomInset: detailsHeight + Layout.contentInset * 2,
                preview: preview
            )
            .id(card.id)
            .overlay { HeroScrim() }
            .backgroundExtensionEffect()
            .accessibilityHidden(true)

            // One row, so a narrow window wraps the title before anything
            // beside it could sit on it.
            HStack(alignment: .bottom, spacing: Spacing.xxl) {
                details
                    .background {
                        if needsSolidBacking {
                            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                                .fill(.black.opacity(0.85))
                                .padding(-Spacing.xl)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { detailsHeight = $0 }
                Spacer(minLength: 0)
                accessory()
            }
            .padding(Layout.contentInset)
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        // The length and the 4K mark come from the file, read off the main thread.
        .task(id: card.videoFileURL) {
            let url = card.videoFileURL
            let read = await DetailFileFacts.read(url)
            guard !Task.isCancelled else { return }
            facts = HeroFileFacts(url: url, facts: read)
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            Text(card.title)
                .font(.system(size: FontSize.heroTitle, weight: .bold))
                .lineLimit(2)
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
            infoLine
            actions()
                .padding(.top, Spacing.lg)
        }
        .frame(maxWidth: HeroBannerMetrics.textWidth, alignment: .leading)
    }

    /// Site · length · subtitles, and 4K when it is; what is not known is left
    /// out. How far along it is, Resume's capsule shows.
    @ViewBuilder
    private var infoLine: some View {
        let shown = facts.url == card.videoFileURL ? facts.facts : DetailFileFacts()
        let line = DetailWording.infoLine(
            site: card.site, duration: shown.duration ?? card.watched?.duration, subtitles: subtitles,
            localizer: localizer
        )
        if !line.isEmpty || shown.badge != nil {
            HStack(spacing: Spacing.md) {
                if !line.isEmpty {
                    Text(line).lineLimit(1)
                }
                if let badge = shown.badge {
                    Text(badge)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, Spacing.sm)
                        .padding(.vertical, Spacing.xxs)
                        .overlay { RoundedRectangle(cornerRadius: Radius.control).strokeBorder(.white.opacity(0.6)) }
                }
            }
            .font(.title3)
            .foregroundStyle(.white.opacity(0.85))
        }
    }
}

enum HeroBannerMetrics {
    /// The words never run wider than this, however wide the window.
    static let textWidth: CGFloat = 600
}

/// The darkening on the large picture: from the leading edge under the
/// words, and at the bottom into the window's own colour, so what follows
/// the picture starts without a seam.
private struct HeroScrim: View {
    var body: some View {
        let window = Color(nsColor: .windowBackgroundColor)
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.6), location: 0),
                    .init(color: .black.opacity(0.3), location: 0.5),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .leading, endPoint: .trailing
            )
            // Under the words, however wide the window.
            .frame(maxWidth: 960)
            .frame(maxWidth: .infinity, alignment: .leading)
            LinearGradient(
                stops: [
                    .init(color: window.opacity(0), location: 0.5),
                    .init(color: window.opacity(0.7), location: 0.85),
                    .init(color: window, location: 1),
                ],
                startPoint: .top, endPoint: .bottom
            )
        }
        .allowsHitTesting(false)
    }
}

/// The file's facts and the file they were read from, so a picture turned
/// to another video never shows the last one's length.
private struct HeroFileFacts {
    var url: URL?
    var facts = DetailFileFacts()
}

/// What the large picture reads from the video file itself: its length and its size.
struct DetailFileFacts: Equatable {
    var duration: Double?
    var badge: String?

    static func read(_ url: URL?) async -> DetailFileFacts {
        guard let url else { return DetailFileFacts() }
        let asset = AVURLAsset(url: url)
        var facts = DetailFileFacts()
        if let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0 {
            facts.duration = duration
        }
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let size = try? await track.load(.naturalSize) {
            facts.badge = DetailWording.resolutionBadge(width: abs(size.width), height: abs(size.height))
        }
        return facts
    }
}
