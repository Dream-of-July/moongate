import MoongateCore
import SwiftUI

/// The only custom glass in the app: the short message above the bottom edge
/// and the hint while a link is dragged over the window. They share one
/// container, so one turns into the other.
struct FeedbackGlass: View {
    @ObservedObject var workspace: LibraryWorkspaceModel
    let isDropTargeted: Bool
    @Namespace private var namespace
    @EnvironmentObject private var localizer: Localizer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GlassEffectContainer(spacing: Spacing.xl) {
            if isDropTargeted {
                Label(localizer.t(L.Library.dropToDownload), systemImage: "arrow.down.circle")
                    .font(.title3.weight(.semibold))
                    .padding(.horizontal, 22)
                    .padding(.vertical, 14)
                    .glassEffect(.regular, in: .capsule)
                    .glassEffectID("feedback", in: namespace)
                    .allowsHitTesting(false)
            } else if let toast = workspace.toast {
                message(toast)
                    .glassEffect(.regular, in: .rect(cornerRadius: 18, style: .continuous))
                    .glassEffectID("feedback", in: namespace)
                    .accessibilityElement(children: .contain)
            }
        }
        .padding(Spacing.xxl)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: workspace.toast)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: isDropTargeted)
    }

    private func message(_ toast: LibraryWorkspaceModel.Toast) -> some View {
        HStack(spacing: Spacing.lg) {
            Image(systemName: toast.style == .warning ? "exclamationmark.triangle.fill" : "info.circle")
                .foregroundStyle(toast.style == .warning ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
            WidthCap(width: 360) {
                Text(toast.message)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let action = toast.action {
                Button(localizer.t(L.Library.undo)) { workspace.performToastAction(action) }
                    .controlSize(.small)
            }
            Button(localizer.t(L.Library.dismissNotice), systemImage: "xmark") { workspace.closeToast() }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help(localizer.t(L.Library.dismissNotice))
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// As wide as its content, up to a limit. `frame(maxWidth:)` would always
/// take the limit.
private struct WidthCap: SwiftUI.Layout {
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(capped(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }

    private func capped(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: min(proposal.width ?? width, width), height: proposal.height)
    }
}
