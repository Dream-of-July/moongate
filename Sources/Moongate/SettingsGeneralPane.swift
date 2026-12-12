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
