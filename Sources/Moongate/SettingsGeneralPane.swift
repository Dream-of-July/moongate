import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - 通用

extension SettingsView {
    @ViewBuilder
    var generalPane: some View {
        languageSection
        notificationsSection
        downloadDefaultsSection
        updateSection
    }

    // MARK: 版本与更新（原「关于」页）

    /// 一行：左边是当前版本，右边是检查按钮；有新版本时同一个按钮写「查看更新…」，不另加一行。
    /// 版本说明在「帮助」菜单。
    private var updateSection: some View {
        Section {
            LabeledContent(localizer.t(L.Update.currentVersion)) {
                HStack(spacing: Spacing.lg) {
                    Text(updater.currentVersion)
                        .monospacedDigit()
                        .textSelection(.enabled)
                    Button(localizer.t(updater.updateAvailable ? L.Update.viewUpdate : L.Update.check)) {
                        startUpdateCheckFromSettings()
                    }
                    .disabled(!updater.canCheckForUpdates)
                }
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

    private var languageSection: some View {
        Section {
            Picker(localizer.t(L.Settings.appLanguage), selection: $draft.appLanguage) {
                Text(localizer.t(L.Settings.followSystem)).tag("auto")
                Text(localizer.t(L.Settings.langHans)).tag("zh-Hans")
                Text(localizer.t(L.Settings.langHant)).tag("zh-Hant")
                Text(localizer.t(L.Settings.langEn)).tag("en")
            }
        } header: {
            Text(localizer.t(L.Settings.languageSection))
        } footer: {
            Text(localizer.t(L.Settings.appLanguageFooter))
        }
    }

    /// 一个开关管通知和提示音（两项设置一起写，Windows 读到的也一致）。
    private var notificationsSection: some View {
        Section {
            Toggle(localizer.t(L.Settings.completionReminder), isOn: $draft.completionReminderEnabled)
        } header: {
            Text(localizer.t(L.Settings.notificationsSection))
        } footer: {
            Text(localizer.t(L.Settings.notificationsHelp))
        }
    }
}
