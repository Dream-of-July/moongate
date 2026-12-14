import MoongateRemoteCore
import SwiftUI

/// A cover from the Mac, or a quiet placeholder while it loads or when there
/// is none. Content, so no glass.
struct CoverImage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.displayScale) private var scale
    let item: RemoteItem
    var points: CGFloat = 200

    @State private var image: UIImage?

    var body: some View {
        let width = CoverStore.bucket(points: points, scale: scale)
        // The picture is an overlay so it never sizes the view: a filled
        // image in a ZStack kept its landscape size after a rotation.
        Rectangle()
            .fill(Color(.secondarySystemBackground))
            .overlay {
                if let image = image ?? model.covers.cached(item, width: width) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                } else {
                    Image(systemName: "film")
                        .font(.system(size: points * 0.14))
                        .foregroundStyle(.quaternary)
                }
            }
            .clipped()
        .task(id: "\(item.id)-\(item.coverRevision ?? "")-\(width)-\(model.isOnline)") {
            guard image == nil || image !== model.covers.cached(item, width: width) else { return }
            let loaded = await model.covers.image(for: item, width: width)
            withAnimation(.easeOut(duration: 0.2)) { image = loaded }
        }
    }
}

/// The TV app's watched line: white on a faint track, never the accent.
struct WatchedLine: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.3))
                Capsule().fill(.white).frame(width: max(3, geo.size.width * fraction))
            }
        }
        .frame(height: 3)
    }
}

/// A 16:9 card with title and one status line under it.
struct ItemCard: View {
    @Environment(AppModel.self) private var model
    let item: RemoteItem
    var width: CGFloat = 200

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CoverImage(item: item, points: width)
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay(alignment: .bottom) { progressOverlay }
                .clipShape(.rect(cornerRadius: 12))
                .contentShape(.rect(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(statusLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var progressOverlay: some View {
        if item.state == .processing, let p = item.progress {
            ProgressView(value: p)
                .tint(.white)
                .padding(8)
                .background(.black.opacity(0.45))
        } else if let f = model.positions.fraction(for: item.id), f > 0 {
            WatchedLine(fraction: f).padding(8)
        }
    }

    private var statusLine: String {
        if let stage = item.stage, item.state != .ready { return RemoteWording.status(stage, progress: item.progress) }
        var parts: [String] = []
        if let site = item.site { parts.append(site) }
        if let d = Format.duration(item.duration) { parts.append(d) }
        if parts.isEmpty { parts.append(Format.date(item.addedAt)) }
        return parts.joined(separator: " · ")
    }
}

/// Cards sink a little under the finger, like the TV app's.
struct PressableCard: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// A titled horizontal row of cards that snaps card by card.
struct Shelf: View {
    let title: String
    let items: [RemoteItem]
    /// Cards across the screen: 1.2 for the first shelf, 2 for the rest.
    var count: Int = 2
    var span: Int = 1
    let namespace: Namespace.ID

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.title3.bold())
                .padding(.horizontal, 20)
                .accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(items) { item in
                        NavigationLink(value: item) {
                            ItemCard(item: item, width: 260)
                                .matchedTransitionSource(id: item.id, in: namespace)
                        }
                        .buttonStyle(PressableCard())
                        .containerRelativeFrame(.horizontal, count: count, span: span, spacing: 12)
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, 20, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
        }
    }
}
