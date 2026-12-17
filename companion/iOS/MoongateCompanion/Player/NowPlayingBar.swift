import AVFoundation
import MoongateRemoteCore
import SwiftUI
import UIKit

/// The video put away with 收起, in the bar above the tabs, as Music keeps
/// the song there: the live picture, the title, play or pause and forward
/// 10 s (the narrow bar, beside the minimised tabs, drops the forward).
/// No close: as in Music the bar stays with what was playing, and leaves
/// when the video ends; a close there only made the tabs jump.
/// Tapping it brings the player back.
struct NowPlayingBar: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @Environment(\.playerZoomNamespace) private var zoomNamespace
    let controller: PlayerController
    /// Counts presses, for the arrow's turn.
    @State private var skips = 0

    var body: some View {
        let inline = placement == .inline
        HStack(spacing: inline ? 6 : 10) {
            Button {
                PlayerPresenter.shared.expand()
            } label: {
                HStack(spacing: inline ? 8 : 10) {
                    // 16:9 at 28 pt high, 24 in the narrow bar: Music keeps
                    // the cover there too, it is how the bar is recognised.
                    LivePicture(player: controller.player)
                        .frame(width: inline ? 42 : 50, height: inline ? 24 : 28)
                        .clipShape(.rect(cornerRadius: inline ? 5 : 6))
                    Text(controller.item.title)
                        .font(inline ? .footnote.weight(.semibold) : .subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(controller.item.title)
            .accessibilityHint("打开播放器")
            Button {
                controller.togglePlay()
            } label: {
                Image(systemName: controller.intendsToPlay ? "pause.fill" : "play.fill")
                    .font(.system(size: inline ? 15 : 18, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 36, height: 36)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(controller.intendsToPlay ? "暂停" : "播放")
            if !inline {
                Button {
                    skips += 1
                    controller.skip(by: 10)
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.system(size: 17, weight: .semibold))
                        .symbolEffect(.rotate.clockwise.byLayer, options: .speed(1.6), value: skips)
                        .frame(width: 36, height: 36)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("前进 10 秒")
            }
        }
        .padding(.leading, inline ? 8 : 10)
        .padding(.trailing, 6)
        // The bar's height is the system's: past this size the title was cut.
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        // The player grows out of the whole bar, as Music's does. Cut as the
        // bar is, a capsule: a corner radius past half the height cut the
        // ends into points and hid the buttons at the end.
        .modifier(BarZoomSource(namespace: zoomNamespace))
    }
}

/// A source may only be cut by a rounded rectangle: half the bar's own
/// height with circular corners is the capsule, at either size of the bar.
private struct BarZoomSource: ViewModifier {
    let namespace: Namespace.ID?
    @State private var height: CGFloat = 0

    func body(content: Content) -> some View {
        if let namespace {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                .matchedTransitionSource(id: PlayerPresenter.barZoomID, in: namespace) {
                    $0.clipShape(.rect(cornerRadius: height / 2, style: .circular))
                }
        } else {
            content
        }
    }
}

/// The video itself, small, from the same player: no second copy.
private struct LivePicture: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        view.playerLayer.videoGravity = .resizeAspectFill
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
