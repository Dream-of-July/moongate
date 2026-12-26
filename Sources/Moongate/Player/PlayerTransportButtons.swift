import AVKit
import SwiftUI

/// A symbol on the bar: bare at rest, on a soft disc under the pointer. The
/// bar is the glass; a second glass shape in it would only add edges.
struct PlayerTransportButtonStyle: ButtonStyle {
    let width: CGFloat
    let height: CGFloat
    /// What it opens is open.
    var isOn = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, style: self)
    }

    private struct Face: View {
        let configuration: Configuration
        let style: PlayerTransportButtonStyle
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .frame(width: style.width, height: style.height)
                .background(.white.opacity(fill), in: .capsule)
                .opacity(isEnabled ? 1 : 0.35)
                .contentShape([.interaction, .focusEffect], .capsule)
                .onHover { isHovered = $0 }
        }

        /// Light enough that the symbol keeps 4.5:1 on it over a white picture.
        private var fill: Double {
            guard isEnabled else { return 0 }
            if configuration.isPressed { return 0.28 }
            if isHovered { return style.isOn ? 0.18 : 0.12 }
            return style.isOn ? 0.15 : 0
        }
    }
}

extension EnvironmentValues {
    /// The player AirPlay sends. Without it the system's picker on the Mac
    /// only changes where the sound goes. The page sets it on the bar.
    @Entry var playerTransportRoutePlayer: AVPlayer?
}

/// The system's AirPlay button: its symbol, its list of devices, its state.
struct PlayerTransportRoutePicker: NSViewRepresentable {
    let help: String
    let menu: (AnyObject, Bool) -> Void
    @Environment(\.playerTransportRoutePlayer) private var player

    func makeCoordinator() -> Coordinator { Coordinator(menu: menu) }

    func makeNSView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.isRoutePickerButtonBordered = false
        view.setRoutePickerButtonColor(.white, for: .normal)
        view.setRoutePickerButtonColor(.white, for: .normalHighlighted)
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: AVRoutePickerView, context: Context) {
        context.coordinator.menu = menu
        if view.player !== player { view.player = player }
        view.toolTip = help
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency AVRoutePickerViewDelegate {
        var menu: (AnyObject, Bool) -> Void
        init(menu: @escaping (AnyObject, Bool) -> Void) { self.menu = menu }

        func routePickerViewWillBeginPresentingRoutes(_ view: AVRoutePickerView) { menu(view, true) }
        func routePickerViewDidEndPresentingRoutes(_ view: AVRoutePickerView) { menu(view, false) }
    }
}
