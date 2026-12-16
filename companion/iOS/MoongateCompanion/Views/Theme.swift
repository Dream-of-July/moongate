import SwiftUI

/// Spacing and shape tokens every screen uses, so pages line up. Shared
/// with the Mac design spec (cards 16:9, radius 12, spacing 12).
enum Theme {
    /// Side margin of every page.
    static let margin: CGFloat = 20
    /// Gap between cards in a row or grid.
    static let cardSpacing: CGFloat = 12
    /// Corner radius of a card's image.
    static let cardRadius: CGFloat = 12
    /// Gap between shelves or page sections.
    static let sectionSpacing: CGFloat = 28
    /// Card image shape.
    static let cardAspect: CGFloat = 16 / 9
    /// Widest a primary button grows on a wide screen.
    static let maxButtonWidth: CGFloat = 360

    /// The app's one tint: white on the dark ground, so no control turns
    /// system blue. Colour is left for what means something: red for
    /// destructive or failed, orange for "needs you".
    static let accent = Color.white
}

extension View {
    /// The one primary button of a screen: neutral, highest contrast on the
    /// ground it sits on, never blue: white with black words on the dark
    /// ground, like the white button on the Mac's big picture. If the glass
    /// greys out on device, change it here only (e.g. to
    /// `.borderedProminent` with a capsule shape).
    func primaryButton() -> some View {
        buttonStyle(.glassProminent)
            .tint(Color(.label))
            .foregroundStyle(Color(.systemBackground))
            .controlSize(.large)
    }

    /// A secondary round button floating over content (i, …, player
    /// controls).
    func glassCircle(_ size: ControlSize = .large) -> some View {
        buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(size)
    }
}

extension EnvironmentValues {
    /// The namespace cards register their zoom source in; set by each tab's
    /// navigation stack.
    @Entry var itemZoomNamespace: Namespace.ID? = nil

    /// The height of the status bar area at the top of the window, so a
    /// page that runs under the bars knows where they end. Set at the root.
    @Entry var screenTopInset: CGFloat = 0
}
