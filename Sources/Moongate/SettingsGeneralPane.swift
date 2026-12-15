import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
import UserNotifications
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - 通用

extension SettingsView {
    /// 三段，都没有段标题以外的说明：界面语言和完成通知、新下载、版本。
    @ViewBuilder
    var generalPane: some View {
        appSection
        downloadDefaultsSection
        updateSection
    }

    // MARK: 界面语言与完成通知

    /// 页名已经说明了这是什么，所以这一段不要标题。语言那一项带一句说明：
    /// 翻译 App 里「界面语言」和「翻译成什么语言」很容易被当成一回事。
    private var appSection: some View {
        Section {
            Picker(selection: $draft.appLanguage) {
                Text(localizer.t(L.Settings.followSystem)).tag("auto")
                Text(localizer.t(L.Settings.langHans)).tag("zh-Hans")
                Text(localizer.t(L.Settings.langHant)).tag("zh-Hant")
                Text(localizer.t(L.Settings.langEn)).tag("en")
            } label: {
                Label(localizer.t(L.Settings.appLanguage), systemImage: "globe")
                Text(localizer.t(L.Settings.appLanguageFooter))
            }
            // 一个开关管通知和提示音（两项设置一起写，Windows 读到的也一致）。
            Toggle(isOn: $draft.completionReminderEnabled) {
                Label(localizer.t(L.Settings.completionReminder), systemImage: "bell.badge")
            }
            if draft.completionReminderEnabled, notificationsDeniedBySystem {
                LabeledContent {
                    Button(localizer.t(L.Settings.openNotificationSettings)) {
                        openNotificationSettings()
                    }
                } label: {
                    SettingsStatusLabel(text: localizer.t(L.Settings.notificationsOff), tone: .warning)
                }
            }
        }
        .task {
            await refreshNotificationPermission()
        }
    }

    /// 系统里关掉了月之门的通知时，开关仍然有用（提示音照响），但要说一声。
    /// 没有 bundle id 的环境（`swift run`、单元测试）里取通知中心会直接崩溃，所以先看一眼。
    func refreshNotificationPermission() async {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        notificationsDeniedBySystem = status == .denied
    }

    /// 系统设置里月之门的那一页通知设置；打不开时退回通知设置首页。
    private func openNotificationSettings() {
        #if canImport(AppKit)
        let pane = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        if let bundleID = Bundle.main.bundleIdentifier,
           let url = URL(string: pane + "?id=" + bundleID),
           NSWorkspace.shared.open(url) {
            return
        }
        if let url = URL(string: pane) {
            NSWorkspace.shared.open(url)
        }
        #endif
    }

    // MARK: 版本与更新（原「关于」页）

    /// 一行：左边是当前版本，右边是检查按钮；有新版本时同一个按钮写「查看更新…」，不另加一行。
    /// 版本说明在「帮助」菜单。
    private var updateSection: some View {
        Section {
            LabeledContent {
                HStack(spacing: Spacing.lg) {
                    Text(updater.currentVersion)
                        .monospacedDigit()
                        .textSelection(.enabled)
                    Button(localizer.t(updater.updateAvailable ? L.Update.viewUpdate : L.Update.check)) {
                        startUpdateCheckFromSettings()
                    }
                    .disabled(!updater.canCheckForUpdates)
                }
            } label: {
                Label(localizer.t(L.Update.currentVersion), systemImage: "info.circle")
            }
            if let count = updater.taskBlock.visibleCount {
                SettingsStatusLabel(text: localizer.t(L.Update.openTasksBeforeInstall, count), tone: .warning)
            }
        }
    }

    private func startUpdateCheckFromSettings() {
        guard !updater.blockInstallDueToOpenTasks(count: model.queue.openTaskCount) else { return }
        // 更新界面属于主程序；先把设置窗口收起，再交给 Sparkle。
        dismissWindow(id: "settings")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            updater.checkForUpdates()
        }
    }
}
