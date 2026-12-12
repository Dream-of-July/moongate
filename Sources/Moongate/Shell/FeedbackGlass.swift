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
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private var look: FeedbackLook {
        FeedbackLook(reduceTransparency: reduceTransparency, reduceMotion: reduceMotion, increasedContrast: contrast == .increased)
    }

    var body: some View {
        GlassEffectContainer(spacing: Spacing.xl) {
            if isDropTargeted {
                Label(localizer.t(L.Library.dropToDownload), systemImage: "arrow.down.circle")
                    .font(.title3.weight(.semibold))
                    .padding(.horizontal, 22)
                    .padding(.vertical, 14)
                    .modifier(FeedbackSurface(look: look, shape: .capsule, id: "feedback", namespace: namespace))
                    .allowsHitTesting(false)
            } else if let toast = workspace.toast {
                message(toast)
                    .modifier(FeedbackSurface(
                        look: look, shape: .rect(cornerRadius: 18, style: .continuous),
                        id: "feedback", namespace: namespace
                    ))
                    .accessibilityElement(children: .contain)
            }
        }
        .padding(Spacing.xxl)
        .animation(look.animation, value: workspace.toast)
        .animation(look.animation, value: isDropTargeted)
    }

    private func message(_ toast: LibraryWorkspaceModel.Toast) -> some View {
        HStack(spacing: Spacing.lg) {
            Image(systemName: toast.style == .warning ? "exclamationmark.triangle.fill" : "info.circle")
                .foregroundStyle(toast.style == .warning ? AnyShapeStyle(Color.orange) : look.secondaryStyle)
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

/// How the two pieces of feedback look under the system's accessibility
/// settings. Glass is the default; Reduce Transparency gets a solid,
/// high-contrast plate, Reduce Motion a plain fade instead of the morph, and
/// Increase Contrast a visible edge and full-strength secondary text.
struct FeedbackLook: Equatable {
    var reduceTransparency = false
    var reduceMotion = false
    var increasedContrast = false

    var usesGlass: Bool { !reduceTransparency }
    /// The glass morph between the two pieces needs motion.
    var morphs: Bool { usesGlass && !reduceMotion }
    var showsBorder: Bool { reduceTransparency || increasedContrast }
    var borderWidth: CGFloat { increasedContrast ? 1.5 : 1 }
    /// Reduce Motion still fades, briefly; only the morph and its movement
    /// are dropped.
    var animation: Animation { reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.3) }

    var secondaryStyle: AnyShapeStyle {
        increasedContrast ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)
    }
}

/// Glass, or the solid plate that replaces it.
private struct FeedbackSurface<S: InsettableShape>: ViewModifier {
    let look: FeedbackLook
    let shape: S
    let id: String
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        Group {
            if look.usesGlass {
                if look.morphs {
                    content
                        .glassEffect(.regular, in: shape)
                        .glassEffectID(id, in: namespace)
                } else {
                    content
                        .glassEffect(.regular, in: shape)
                        .transition(.opacity)
                }
            } else {
                content
                    .background(Color(nsColor: .windowBackgroundColor), in: shape)
                    .transition(.opacity)
            }
        }
        .overlay {
            if look.showsBorder {
                shape.strokeBorder(Color(nsColor: .separatorColor).opacity(look.increasedContrast ? 1 : 0.6),
                                   lineWidth: look.borderWidth)
            }
        }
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
