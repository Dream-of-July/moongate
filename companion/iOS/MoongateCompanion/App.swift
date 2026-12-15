import AVFoundation
import MoongateRemoteCore
import SwiftUI
import UIKit

/// Browse screens stay upright, like Music and the TV app; only the player
/// turns. The player widens the mask while it is on screen.
@MainActor
enum OrientationLock {
    nonisolated(unsafe) private(set) static var mask: UIInterfaceOrientationMask = .portrait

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
        OrientationLock.mask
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
                .onOpenURL { model.pair(with: $0.absoluteString) }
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

    var body: some View {
        Group {
            if model.pairing == nil {
                PairingView()
            } else {
                MainTabs()
            }
        }
        .fullScreenCover(isPresented: Binding(
            get: { presenter.controller != nil },
            set: { if !$0 { presenter.close() } }
        )) {
            if let controller = presenter.controller {
                PlayerScreen(controller: controller)
            }
        }
    }
}

enum Format {
    static func duration(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        let s = Int(seconds.rounded())
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    /// "1 小时 8 分钟" for a detail page.
    static func longDuration(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        let m = Int((seconds / 60).rounded())
        if m < 1 { return "\(Int(seconds)) 秒" }
        return m >= 60 ? "\(m / 60) 小时 \(m % 60) 分钟" : "\(m) 分钟"
    }

    /// "1:05" or "1:02:05", for the player's clock.
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func resolution(_ video: VideoTrackInfo?) -> String? {
        guard let v = video else { return nil }
        let short = min(v.width, v.height)
        switch short {
        case 2000...: return "4K"
        case 1400...: return "2K"
        case 1000...: return "1080p"
        case 700...: return "720p"
        default: return "\(short)p"
        }
    }

    static func language(_ code: String?) -> String? {
        guard let code else { return nil }
        return Locale(identifier: "zh-Hans").localizedString(forIdentifier: code) ?? code
    }

    static func date(_ date: Date) -> String {
        date.formatted(.dateTime.year().month().day())
    }
}
