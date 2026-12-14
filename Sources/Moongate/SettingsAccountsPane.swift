import SwiftUI
import WebKit
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - 账号

extension SettingsView {
    @ViewBuilder
    var accountsPane: some View {
        Section {
            ForEach(CookieSites.all, id: \.key) { site in
                siteLoginRow(site)
            }
        } header: {
            Text(localizer.t(L.Settings.loginSection))
        } footer: {
            Text(localizer.t(L.Settings.loginFooter))
        }
        Section {
            clearAllLoginsRow
        } footer: {
            Text(localizer.t(L.Settings.clearLoginHelp))
        }
        SettingsRemoteSection()
    }

    // MARK: 每个站点一行：状态 + 一个动作

    private func siteLoginRow(_ site: CookieSite) -> some View {
        let isSignedIn: Bool = siteLoginStates[site.key] == .ready
        return LabeledContent {
            if isSignedIn {
                Button(localizer.t(L.Settings.signOut), role: .destructive) {
                    pendingSignOutSiteKey = site.key
                    showSignOutConfirm = true
                }
            } else {
                Button(localizer.t(L.Settings.signInEllipsis)) {
                    startLogin(site)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(siteDisplayName(site))
                Text(localizer.t(isSignedIn ? L.Settings.loginStatusSignedIn : L.Settings.loginStatusSignedOut))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func siteDisplayName(_ site: CookieSite) -> String {
        if site.key == CookieSites.bilibili.key {
            return localizer.t(L.Login.siteBilibili)
        }
        return "YouTube"
    }

    private var clearAllLoginsRow: some View {
        Button(localizer.t(L.Settings.clearAppLogin), role: .destructive) {
            showClearConfirm = true
        }
        .disabled(!hasAnySavedLogin)
        .confirmationDialog(
            localizer.t(L.Settings.clearLoginDialogTitle),
            isPresented: $showClearConfirm
        ) {
            Button(localizer.t(L.Settings.clearLoginAction), role: .destructive) {
                clearAllLogins()
            }
            Button(localizer.t(L.Common.cancel), role: .cancel) {}
        } message: {
            Text(localizer.t(L.Settings.clearLoginHelp))
        }
        .confirmationDialog(
            localizer.t(L.Settings.signOutDialogTitle, pendingSignOutSiteName),
            isPresented: $showSignOutConfirm
        ) {
            Button(localizer.t(L.Settings.signOut), role: .destructive) {
                signOutPendingSite()
            }
            Button(localizer.t(L.Common.cancel), role: .cancel) {}
        } message: {
            Text(localizer.t(L.Settings.signOutDialogMessage))
        }
    }

    private var pendingSignOutSiteName: String {
        guard let key = pendingSignOutSiteKey,
              let site = CookieSites.all.first(where: { $0.key == key }) else {
            return ""
        }
        return siteDisplayName(site)
    }

    // MARK: 登录

    /// 登录面板直接开在设置窗口上，不用先关掉设置。
    private func startLogin(_ site: CookieSite) {
        // 先把草稿落盘：登录面板打开期间不应有悬而未决的保存。
        guard commitDraftImmediately() else { return }
        settingsLoginRequest = SettingsLoginRequest(site: site.loginSite)
    }

    func settingsLoginSheet(for request: SettingsLoginRequest) -> some View {
        LoginSheet(
            site: request.site,
            startURL: nil,
            onComplete: {
                settingsLoginRequest = nil
                refreshLoginStatus()
                // 正在等这个站点登录的下载，登录后接着重试。
                model.queue.retryFailedNeedingLogin(site: request.site)
            },
            onCancel: {
                settingsLoginRequest = nil
                refreshLoginStatus()
            }
        )
        .environmentObject(localizer)
    }

    // MARK: 状态

    /// 只读取「有没有有效的登录」这一判定；cookie 的内容不会被显示或记录。
    func refreshLoginStatus() {
        var states: [String: CookieExportVerdict] = [:]
        for site in CookieSites.all {
            let records: [NetscapeCookieFile.Record] =
                (try? NetscapeCookieFile.read(from: AppSettings.siteCookieFileURL(site.key))) ?? []
            states[site.key] = CookieSites.savedLoginVerdict(site, records: records)
        }
        siteLoginStates = states
        hasAnySavedLogin = !cookieJarFileURLs().isEmpty
    }

    // MARK: 退出登录

    private func signOutPendingSite() {
        guard let key = pendingSignOutSiteKey,
              let site = CookieSites.all.first(where: { $0.key == key }) else {
            return
        }
        pendingSignOutSiteKey = nil
        NetscapeCookieFile.clear(at: AppSettings.siteCookieFileURL(site.key))
        refreshLoginStatus()
        // 登录面板里的网页会话也要一并清掉，否则下次打开会被当成仍然登录着。
        let cookieStore: WKHTTPCookieStore = WKWebsiteDataStore.default().httpCookieStore
        cookieStore.getAllCookies { cookies in
            for cookie in cookies where CookieSites.domainAllowed(site, cookie.domain) {
                cookieStore.delete(cookie)
            }
        }
    }

    private func clearAllLogins() {
        // 清掉所有按站点隔离的登录文件，外加可能残留的旧版全局文件。
        for url in cookieJarFileURLs() {
            NetscapeCookieFile.clear(at: url)
        }
        NetscapeCookieFile.clear(at: AppSettings.cookieFileURL)
        refreshLoginStatus()
        WKWebsiteDataStore.default().removeData(
            ofTypes: [WKWebsiteDataTypeCookies, WKWebsiteDataTypeLocalStorage,
                      WKWebsiteDataTypeIndexedDBDatabases, WKWebsiteDataTypeSessionStorage],
            modifiedSince: .distantPast
        ) {
            refreshLoginStatus()
        }
    }

    private func cookieJarFileURLs() -> [URL] {
        let fm = FileManager.default
        let dynamic: [URL] = (try? fm.contentsOfDirectory(
            at: AppSettings.cookieDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ))?.filter { $0.pathExtension == "txt" } ?? []
        let known: [URL] = CookieSites.all.map { AppSettings.siteCookieFileURL($0.key) }
        return Array(Set(dynamic + known)).filter { fm.fileExists(atPath: $0.path) }
    }
}
