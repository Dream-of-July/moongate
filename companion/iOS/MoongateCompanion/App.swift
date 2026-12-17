import AVFoundation
import MoongateRemoteCore
import SwiftUI
import UIKit

/// Browse screens stay upright on a phone, like Music and the TV app; only
/// the player turns. The player widens the mask while it is on screen. A
/// screen that is roomy both ways (the unfolded iPhone) is never turned: it
/// is held whichever way it is, so the lock leaves it alone.
@MainActor
enum OrientationLock {
    nonisolated(unsafe) private(set) static var mask: UIInterfaceOrientationMask = .portrait

    /// Regular width and height: no reason to turn anything.
    nonisolated static func isRoomy(_ traits: UITraitCollection) -> Bool {
        traits.userInterfaceIdiom == .pad || (traits.horizontalSizeClass == .regular && traits.verticalSizeClass == .regular)
    }

    /// The mask for one window: the requested one, or every way on a roomy screen.
    nonisolated static func mask(for window: UIWindow?) -> UIInterfaceOrientationMask {
        guard let traits = window?.windowScene?.traitCollection ?? window?.traitCollection else { return mask }
        if traits.userInterfaceIdiom == .pad { return .all }
        return isRoomy(traits) ? .allButUpsideDown : mask
    }

    static func set(_ newMask: UIInterfaceOrientationMask) {
        mask = newMask
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                // The player is a full-screen cover: every presented layer
                // has to hear about the new mask, not only the root.
                var controller = window.rootViewController
                while let current = controller {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    controller = current.presentedViewController
                }
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationLock.mask(for: window)
    }
}

@main
struct MoongateCompanionApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onOpenURL { model.open(link: $0.absoluteString) }
                .task {
                    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                    model.start()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { model.becameActive() }
                }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var presenter = PlayerPresenter.shared
    /// Where the status bar ends, for pages whose picture runs under it.
    @State private var topInset: CGFloat = 0
    /// The strips the system keeps at the sides (the folded iPhone's), for
    /// pages whose picture runs under them.
    @State private var sideInsets = EdgeInsets()
    @State private var screenHeight: CGFloat = 0
    @Namespace private var playerZoom

    var body: some View {
        Group {
            MainTabs()
        }
        .environment(\.screenTopInset, topInset)
        .environment(\.screenSideInsets, sideInsets)
        .environment(\.screenHeight, screenHeight)
        .environment(\.playerZoomNamespace, playerZoom)
        .background {
            // Reaches under the status bar, so it reads the window's insets.
            Color.clear
                .ignoresSafeArea()
                .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { insets in
                    topInset = insets.top
                    sideInsets = EdgeInsets(top: 0, leading: insets.leading, bottom: 0, trailing: insets.trailing)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { screenHeight = $0 }
        }
        // A video app: always dark, like the player and the TV app. Info.plist
        // sets the same style, so the launch is dark too.
        .preferredColorScheme(.dark)
        .alert(switchTitle, isPresented: Binding(
            get: { model.pendingInvite != nil },
            set: { if !$0 { model.answerPendingInvite(pair: false) } }
        )) {
            Button("配对") { model.answerPendingInvite(pair: true) }
            Button("取消", role: .cancel) { model.answerPendingInvite(pair: false) }
        } message: {
            if let switchMessage { Text(switchMessage) }
        }
        .alert(model.linkMessage ?? "", isPresented: Binding(
            get: { model.linkMessage != nil },
            set: { if !$0 { model.dismissLinkMessage() } }
        )) {
            Button("好") { model.dismissLinkMessage() }
        }
        .fullScreenCover(isPresented: Binding(
            get: { presenter.controller != nil },
            // The system only puts the player away itself with the zoom's
            // own swipe down, which means 收起, as the player's swipe does.
            set: { if !$0 { presenter.collapse() } }
        ), onDismiss: { presenter.screenDismissed() }) {
            // Always out of the bar above the tabs and back into it: one
            // way in and one swipe down, the system's, which follows the
            // finger and shrinks the player into the bar.
            if let controller = presenter.onScreen {
                PlayerScreen(controller: controller)
                    .navigationTransition(.zoom(sourceID: PlayerPresenter.barZoomID, in: playerZoom))
            }
        }
        // One white tint so nothing turns system blue. Last, so the alerts
        // and the player above get it too.
        .tint(Theme.accent)
    }
}

extension RootView {
    /// Pairing the same Mac again keeps everything; another one replaces it.
    private var isSameMac: Bool { model.pendingInvite?.hostName == model.pairing?.hostName }

    fileprivate var switchTitle: String {
        let name = model.pendingInvite?.hostName ?? ""
        return isSameMac ? "重新和“\(name)”配对？" : "换成和“\(name)”配对？"
    }

    fileprivate var switchMessage: String? {
        guard !isSameMac, let current = model.pairing?.hostName else { return nil }
        return "“\(current)”的资料库和观看记录会从本机清除。"
    }
}

enum Format {
    /// "1:05" or "1:02:05", for the player's clock.
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    static func resolution(_ video: VideoTrackInfo?) -> String? {
        guard let v = video else { return nil }
        let short = min(v.width, v.height)
        switch short {
        case 2000...: return "4K"
        case 1400...: return "1440p"
        case 1000...: return "1080p"
        case 700...: return "720p"
        default: return "\(short)p"
        }
    }

    static func date(_ date: Date) -> String {
        date.formatted(.dateTime.year().month().day())
    }
}
