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

    /// 因为还有任务没完成而没去检查更新时的提示，数字跟着队列走。
    @Published private(set) var taskBlock = UpdateTaskBlock()
    @Published private(set) var canCheckForUpdates = false
    @Published private var badgeState: UpdateBadgeState = .none
    /// Sparkle 找到了还没处理的更新时为 true；用于驱动设置里的红点。
    var updateAvailable: Bool { badgeState.showsBadge }
    var prepareForUpdateUI: (@MainActor () -> Void)?

    private var updaterController: SPUStandardUpdaterController!
    private var canCheckObservation: NSKeyValueObservation?
    private var openTasksSubscription: AnyCancellable?

    /// Tests pass false: outside an app bundle Sparkle shows an error alert
    /// and waits for a click.
    init(startsUpdater: Bool = true) {
        super.init()
        updaterController = SPUStandardUpdaterController(
            startingUpdater: startsUpdater,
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
        updaterController.checkForUpdates(nil)
    }

    /// 「检查更新」的各个入口共用：还有任务没完成时先不检查，原因由设置里的更新区显示。
    func blockInstallDueToOpenTasks(count: Int) -> Bool {
        taskBlock.refusesCheck(openTaskCount: count)
    }

    /// 让提示里的数字跟上队列；任务全部结束后提示自己消失。
    func followOpenTasks(in queue: QueueManager) {
        openTasksSubscription = queue.$items
            .map { QueueManager.openTaskCount(in: $0) }
            .removeDuplicates()
            .sink { [weak self] count in
                self?.taskBlock.openTaskCountDidChange(to: count)
            }
    }

    func openReleasesPage() {
        NSWorkspace.shared.open(releasesPageURL)
    }

    func openRepoPage() {
        NSWorkspace.shared.open(repoURL)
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
