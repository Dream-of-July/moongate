import AppKit
import Combine
import Foundation
import Sparkle
#if canImport(MoongateCore)
import MoongateCore
#endif

/// macOS 更新服务：交给 Sparkle 处理 appcast、下载、EdDSA 校验、替换与重启。
@MainActor
final class UpdateService: NSObject, ObservableObject {

    enum State: Equatable {
        case idle
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var canCheckForUpdates = false
    @Published private var badgeState: UpdateBadgeState = .none
    /// Sparkle 找到了还没处理的更新时为 true；用于驱动设置里的红点。
    var updateAvailable: Bool { badgeState.showsBadge }
    var prepareForUpdateUI: (@MainActor () -> Void)?

    private var updaterController: SPUStandardUpdaterController!
    private var canCheckObservation: NSKeyValueObservation?

    override init() {
        super.init()
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: self
        )
        canCheckForUpdates = updaterController.updater.canCheckForUpdates
        canCheckObservation = updaterController.updater.observe(
            \.canCheckForUpdates,
             options: [.initial, .new]
        ) { [weak self] updater, change in
            let value = change.newValue ?? updater.canCheckForUpdates
            Task { @MainActor in
                self?.canCheckForUpdates = value
            }
        }
    }

    /// 当前 App 版本（来自 Info.plist）。
    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    var releasesPageURL: URL {
        URL(string: "https://github.com/Dream-of-July/moongate/releases")!
    }

    var repoURL: URL {
        URL(string: "https://github.com/Dream-of-July/moongate")!
    }

    /// 后台更新检查由 Sparkle 的调度驱动（Info.plist: SUEnableAutomaticChecks +
    /// SUScheduledCheckInterval）。此处只暴露用户主动触发的显式检查；不再保留之前那个
    /// silent=true 直接 return 的 no-op（它从不真正检查，注释却声称会，属误导）。
    func checkForUpdates() {
        state = .idle
        updaterController.checkForUpdates(nil)
    }

    func cancel() {
        state = .idle
    }

    /// 「检查更新」的两个入口（App 菜单和设置）共用：还有任务没完成时先不检查，
    /// 把原因写进 `state`，由设置里的更新区显示。
    func blockInstallDueToOpenTasks(count: Int) -> Bool {
        guard count > 0 else { return false }
        state = .failed(t(L.Update.openTasksBeforeInstall, count))
        return true
    }

    func openReleasesPage() {
        NSWorkspace.shared.open(releasesPageURL)
    }

    func openRepoPage() {
        NSWorkspace.shared.open(repoURL)
    }

    private func t(_ key: String, _ args: CVarArg...) -> String {
        let language = (AppLanguage(rawValue: AppSettings.load().appLanguage) ?? .auto).resolved()
        return LocalizedStrings.format(key, language: language, args)
    }
}

extension UpdateService: SPUStandardUserDriverDelegate {
    nonisolated func standardUserDriverWillShowModalAlert() {
        // 「已是最新版本」和各种错误也会弹这个框，所以这里只收起设置，不动红点。
        Task { @MainActor [weak self] in
            self?.prepareForUpdateUI?()
        }
    }
}

/// 红点只跟随 Sparkle 的检查结果和用户的选择。Sparkle 在主线程调用这些方法。
extension UpdateService: SPUUpdaterDelegate {
    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        applyBadgeEvent(.foundUpdate)
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        applyBadgeEvent(.noUpdateFound)
    }

    nonisolated func updater(
        _ updater: SPUUpdater,
        userDidMake choice: SPUUserUpdateChoice,
        forUpdate updateItem: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        switch choice {
        case .skip:
            applyBadgeEvent(.skipped)
        case .install:
            applyBadgeEvent(.installChosen)
        case .dismiss:
            break
        @unknown default:
            break
        }
    }

    nonisolated func userDidCancelDownload(_ updater: SPUUpdater) {
        applyBadgeEvent(.aborted)
    }

    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        applyBadgeEvent(.aborted)
    }

    private nonisolated func applyBadgeEvent(_ event: UpdateBadgeState.Event) {
        MainActor.assumeIsolated {
            badgeState.apply(event)
        }
    }
}
