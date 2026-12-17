import SwiftUI
import WebKit
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - 账号

extension SettingsView {
    /// 页名已经说明了是登录，所以站点那一段不要标题。「清除所有登录…」只在有登录时出现，
    /// 它的说明只写在确认框里。
    @ViewBuilder
    var accountsPane: some View {
        Section {
            ForEach(accountSites, id: \.key) { site in
                siteLoginRow(site)
            }
            Button(localizer.t(L.Settings.otherLogin)) {
                otherLoginAddress = ""
                showingOtherLogin = true
            }
            .alert(localizer.t(L.Settings.otherLogin), isPresented: $showingOtherLogin) {
                TextField(localizer.t(L.Settings.websiteAddress), text: $otherLoginAddress)
                Button(localizer.t(L.Settings.signInEllipsis)) {
                    defer { otherLoginAddress = "" }
                    guard let url = CookieSites.loginURL(otherLoginAddress), let host = url.host?.lowercased() else { return }
                    if let known = CookieSites.forHost(host) {
                        startLogin(known)
                    } else if commitDraftImmediately() {
                        settingsLoginRequest = SettingsLoginRequest(site: host, startURL: url)
                    }
                }
                .disabled(CookieSites.loginURL(otherLoginAddress) == nil)
                Button(localizer.t(L.Common.cancel), role: .cancel) { otherLoginAddress = "" }
            } message: {
                Text(localizer.t(L.Settings.websitePrompt))
            }
        } footer: {
            Text(localizer.t(L.Settings.loginFooter))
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
        if hasAnySavedLogin {
            Section {
                clearAllLoginsRow
            }
        }
        SettingsRemoteSection()
    }

    private var accountSites: [CookieSite] {
        CookieSites.accountSites(savedKeys: savedSiteKeys)
    }

    private func statusText(_ status: CookieSites.AccountStatus) -> String {
        switch status {
        case .signedIn: localizer.t(L.Settings.loginStatusSignedIn)
        case .signedOut: localizer.t(L.Settings.loginStatusSignedOut)
        case .expired: localizer.t(L.Settings.loginExpired)
        case .uncertain: localizer.t(L.Settings.loginUncertain)
        }
    }

    private func siteLoginRow(_ site: CookieSite) -> some View {
        let status = siteLoginStates[site.key] ?? .signedOut
        return LabeledContent {
            HStack {
                if status != .signedIn {
                    Button(localizer.t(savedSiteKeys.contains(site.key) ? L.Settings.signInAgain : L.Settings.signInEllipsis)) {
                        startLogin(site)
                    }
                }
                if savedSiteKeys.contains(site.key) {
                    Button(localizer.t(status == .signedIn ? L.Settings.signOut : L.Settings.removeSavedLogin)) {
                        pendingSignOutSiteKey = site.key
                        showSignOutConfirm = true
                    }
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if status == .signedOut && !savedSiteKeys.contains(site.key) {
                    Text(siteDisplayName(site)).textSelection(.enabled)
                        .accessibilityValue(statusText(status))
                } else {
                    Text(siteDisplayName(site)).textSelection(.enabled)
                    Text(statusText(status)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func siteDisplayName(_ site: CookieSite) -> String {
        if site.key == CookieSites.bilibili.key {
            return localizer.t(L.Login.siteBilibili)
        }
        return site.key == CookieSites.youtube.key ? "YouTube" : site.loginSite
    }

    private var clearAllLoginsRow: some View {
        HStack {
            Spacer(minLength: 0)
            // 行内按钮只是打开确认框，红色的「破坏性」样式留给确认框里的按钮。
            Button(localizer.t(L.Settings.clearAppLogin)) {
                showClearConfirm = true
            }
        }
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
    }

    private var pendingSignOutSiteName: String {
        guard let key = pendingSignOutSiteKey,
              let site = accountSites.first(where: { $0.key == key }) else {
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
            startURL: request.startURL,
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
        let keys = Set(cookieJarFileURLs().map { $0.deletingPathExtension().lastPathComponent })
        savedSiteKeys = keys
        var states: [String: CookieSites.AccountStatus] = [:]
        for site in CookieSites.accountSites(savedKeys: keys) where keys.contains(site.key) {
            let records: [NetscapeCookieFile.Record] =
                (try? NetscapeCookieFile.read(from: AppSettings.siteCookieFileURL(site.key))) ?? []
            states[site.key] = CookieSites.accountStatus(site, records: records)
        }
        siteLoginStates = states
        hasAnySavedLogin = !keys.isEmpty
    }

    // MARK: 退出登录

    private func signOutPendingSite() {
        guard let key = pendingSignOutSiteKey,
              let site = accountSites.first(where: { $0.key == key }) else {
            return
        }
        pendingSignOutSiteKey = nil
        let saved = (try? NetscapeCookieFile.read(from: AppSettings.siteCookieFileURL(site.key))) ?? []
        NetscapeCookieFile.clear(at: AppSettings.siteCookieFileURL(site.key))
        refreshLoginStatus()
        // 登录面板里的网页会话也要一并清掉，否则下次打开会被当成仍然登录着。
        let cookieStore: WKHTTPCookieStore = WKWebsiteDataStore.default().httpCookieStore
        cookieStore.getAllCookies { cookies in
            for cookie in cookies where CookieSites.belongsToLogin(cookie, site: site, saved: saved) {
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
        return (try? fm.contentsOfDirectory(
            at: AppSettings.cookieDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ))?.filter { url in
            guard url.pathExtension == "txt",
                  let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
            return info.isRegularFile == true && info.isSymbolicLink == false
        } ?? []
    }
}
