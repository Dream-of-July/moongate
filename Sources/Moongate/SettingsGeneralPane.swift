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
        updateSection
        aboutSection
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

    private var notificationsSection: some View {
        Section {
            Toggle(localizer.t(L.Settings.completionNotifications), isOn: $draft.completionNotificationsEnabled)
            Toggle(localizer.t(L.Settings.completionSound), isOn: $draft.completionSoundEnabled)
        } header: {
            Text(localizer.t(L.Settings.notificationsSection))
        } footer: {
            Text(localizer.t(L.Settings.notificationsHelp))
        }
    }

    // MARK: 更新

    private var updateSection: some View {
        Section {
            // 一行：左边是当前版本，右边是检查按钮；发布页链接放在说明里。
            LabeledContent(localizer.t(L.Update.currentVersion)) {
                HStack(spacing: Spacing.lg) {
                    Text(updater.currentVersion)
                        .monospacedDigit()
                        .textSelection(.enabled)
                    Button(localizer.t(updateCheckTitleKey)) {
                        startUpdateCheckFromSettings()
                    }
                    .disabled(!updater.canCheckForUpdates)
                }
            }
            if case .failed(let reason) = updater.state {
                SettingsStatusLabel(text: reason, tone: .warning)
            }
        } header: {
            Text(localizer.t(L.Update.sectionTitle))
        } footer: {
            Button(localizer.t(updateFallbackTitleKey)) {
                updater.openReleasesPage()
            }
            .buttonStyle(.link)
        }
    }

    private var updateCheckTitleKey: String {
        if case .failed = updater.state { return L.Common.retry }
        return L.Update.check
    }

    private var updateFallbackTitleKey: String {
        if case .failed = updater.state { return L.Update.openGitHubDownload }
        return L.Update.openReleases
    }

    private func startUpdateCheckFromSettings() {
        guard !updater.blockInstallDueToOpenTasks(count: model.queue.openTaskCount) else { return }
        // 更新界面属于主程序；先把设置窗口收起，再交给 Sparkle。
        dismissWindow(id: "settings")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            updater.checkForUpdates()
        }
    }

    // MARK: 关于

    private var aboutSection: some View {
        Section {
            LabeledContent(localizer.t(L.Settings.aboutAppName)) {
                Button(localizer.t(L.Settings.openGitHubRepo)) {
                    updater.openRepoPage()
                }
                .buttonStyle(.link)
            }
            if let buildLabel = BuildProvenance.current.displayLabel {
                LabeledContent(localizer.t(L.Settings.aboutBuild)) {
                    Text(buildLabel)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                }
                .foregroundStyle(.secondary)
            }
            LabeledContent(localizer.t(L.Settings.initialSetupSection)) {
                Button(localizer.t(L.Settings.restartInitialSetup)) {
                    guard commitDraftImmediately() else { return }
                    model.restartOnboarding()
                    closeSettingsRevealingMainWindow()
                }
            }
        } header: {
            Text(localizer.t(L.Settings.aboutSection))
        } footer: {
            Text(localizer.t(L.Settings.initialSetupDetail))
        }
    }
}
