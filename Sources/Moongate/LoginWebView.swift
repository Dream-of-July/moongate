import AppKit
import SwiftUI
import WebKit
#if canImport(MoongateCore)
import MoongateCore
#endif

/// 站点登录 sheet：内嵌 WKWebView 让用户登录/验证。
/// 状态指示与保存用同一个判定（CookieSites.exportVerdict）：检测到已登录后自动把
/// WKWebsiteDataStore.default() 里属于该站点的 cookies 导出为 Netscape 格式供 yt-dlp 使用，
/// 然后回调 onComplete（调用方关窗并重试）。cookie 内容不会显示，也不会写入日志。
/// 使用持久化的 default 数据存储，登录状态跨 App 重启保留。
struct LoginSheet: View {
    /// 站点标识，如 "youtube.com"
    let site: String
    /// nil 时使用已知站点默认入口；失败页打开时传入原始失败 URL。
    let startURL: URL?
    /// cookies 写入成功后调用（由调用方关窗并触发重试）
    let onComplete: () -> Void
    let onCancel: () -> Void

    @EnvironmentObject private var localizer: Localizer

    @StateObject private var cookieMonitor = LoginCookieMonitor()

    @State private var currentURL: String = ""
    @State private var loadErrorText: String?
    @State private var isLoading = false
    @State private var canGoBack = false
    @State private var webViewCommand: LoginWebViewCommand?
    /// 与保存共用的判定结果，驱动状态指示。
    @State private var verdict: CookieExportVerdict = .empty
    /// 用户点「完成」但还不能继续时的行内提示。
    @State private var noticeText: String?
    @State private var isSaving = false
    /// 已完成或已关闭：之后任何迟到的回调都不再保存或回调，防止重复完成。
    @State private var isFinished = false
    /// 打开时磁盘上已保存的登录指纹：会话与它不同才自动保存并关闭。
    @State private var savedSignature: Set<String> = []
    @State private var autoSaveTask: Task<Void, Never>?
    @State private var autoSaveEligibleSince: Date?

    /// 最后一次 cookie 变化后等待这么久再自动保存，避开登录跳转途中的半成品会话。
    private static let autoSaveQuietNanoseconds: UInt64 = 800_000_000
    /// 页面一直在加载或 cookie 一直在变时，最多等这么久就保存。
    private static let autoSaveMaximumWait: TimeInterval = 8

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            LoginWebView(
                startURL: resolvedStartURL,
                loadErrorMessage: localizer.t(L.Login.loadFailed),
                currentURL: $currentURL,
                loadError: $loadErrorText,
                isLoading: $isLoading,
                canGoBack: $canGoBack,
                command: $webViewCommand
            )
            Divider()
            if let notice = noticeText ?? loadErrorText {
                noticeBanner(notice)
                Divider()
            }
            bottomBar
        }
        .frame(
            minWidth: 720, idealWidth: 960, maxWidth: .infinity,
            minHeight: 520, idealHeight: 680, maxHeight: .infinity
        )
        .onAppear {
            beginMonitoring()
        }
        .onDisappear {
            endMonitoring()
        }
        .onChange(of: cookieMonitor.changeCount) { _, _ in
            refreshVerdict()
        }
        .onChange(of: currentURL) { _, _ in
            refreshVerdict()
        }
        .onChange(of: isLoading) { _, loading in
            guard !loading else { return }
            refreshVerdict()
        }
    }

    // MARK: 头部

    private var header: some View {
        HStack(alignment: .center, spacing: Spacing.lg) {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(titleText)
                    .font(.headline)
                Text(subtitleText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Spacing.lg)
            statusIndicator
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.vertical, Spacing.lg)
    }

    private var statusIndicator: some View {
        Label {
            Text(statusText)
        } icon: {
            Image(systemName: statusSymbolName)
                .foregroundStyle(statusTint)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    private func noticeBanner(_ text: String) -> some View {
        Label {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(Color.orange)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Spacing.xl)
        .padding(.vertical, Spacing.md)
    }

    // MARK: 底部

    private var bottomBar: some View {
        HStack(spacing: Spacing.md) {
            browserControls
            if !displayedHost.isEmpty {
                Text(displayedHost)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(localizer.t(L.Login.loading))
            }
            Spacer(minLength: Spacing.lg)
            Button(localizer.t(L.Common.cancel)) {
                cancel()
            }
            .keyboardShortcut(.cancelAction)
            Button(localizer.t(L.Common.done)) {
                saveAndComplete(userInitiated: true)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(isSaving || isFinished)
            .accessibilityValue(statusText)
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.vertical, Spacing.lg)
    }

    private var browserControls: some View {
        HStack(spacing: Spacing.sm) {
            Button {
                webViewCommand = .back
            } label: {
                Label {
                    Text(localizer.t(L.Login.back))
                } icon: {
                    Image(systemName: "chevron.left")
                }
            }
            .disabled(!canGoBack)
            .help(localizer.t(L.Login.back))
            .accessibilityLabel(localizer.t(L.Login.back))
            .accessibilityHint(localizer.t(L.Login.backHint))

            Button {
                webViewCommand = .reload
            } label: {
                Label {
                    Text(localizer.t(L.Login.reload))
                } icon: {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .help(localizer.t(L.Login.reload))
            .accessibilityLabel(localizer.t(L.Login.reload))
            .accessibilityHint(localizer.t(L.Login.reloadHint))

            Button {
                openCurrentPageInBrowser()
            } label: {
                Label {
                    Text(localizer.t(L.Login.openInBrowser))
                } icon: {
                    Image(systemName: "safari")
                }
            }
            .help(localizer.t(L.Login.openInBrowser))
            .accessibilityLabel(localizer.t(L.Login.openInBrowser))
            .accessibilityHint(localizer.t(L.Login.openInBrowserHint))
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
    }

    // MARK: 文案与状态

    /// 已注册站点（YouTube / 哔哩哔哩）才能判断「是否真正登录」，也才会自动完成。
    private var knownSite: CookieSite? {
        CookieSites.knownSite(site: site, failedURL: startURL)
    }

    private var titleText: String {
        if knownSite != nil {
            return localizer.t(L.Login.title, siteDisplayName)
        }
        return localizer.t(L.Login.verifyTitle, siteDisplayName)
    }

    private var subtitleText: String {
        knownSite != nil ? localizer.t(L.Login.subtitleSignIn) : localizer.t(L.Login.subtitleVerify)
    }

    private var statusText: String {
        guard knownSite != nil else { return localizer.t(L.Login.statusVerify) }
        switch verdict {
        case .ready:
            return localizer.t(L.Login.statusSignedIn)
        case .signedOut, .empty:
            return localizer.t(L.Login.statusSignedOut)
        }
    }

    private var statusSymbolName: String {
        guard knownSite != nil else { return "info.circle" }
        switch verdict {
        case .ready:
            return "checkmark.circle.fill"
        case .signedOut, .empty:
            return "person.crop.circle.badge.questionmark"
        }
    }

    private var statusTint: Color {
        if knownSite != nil, verdict == .ready {
            return Color.green
        }
        return Color.secondary
    }

    private var siteDisplayName: String {
        guard let known = knownSite else { return site }
        if known.key == CookieSites.bilibili.key {
            return localizer.t(L.Login.siteBilibili)
        }
        return "YouTube"
    }

    private var currentPageURL: URL? {
        guard !currentURL.isEmpty else { return nil }
        return URL(string: currentURL)
    }

    private var resolvedStartURL: URL {
        guard let startURL else { return Self.startURL(for: site) }
        // 用户粘贴的无 scheme 链接也能打开。
        if startURL.scheme == nil, let fixed = URL(string: "https://" + startURL.absoluteString) {
            return fixed
        }
        return startURL
    }

    /// 只显示当前页面的 host（不含路径与查询参数），让用户确认自己在哪个网站上输入密码。
    private var displayedHost: String {
        Self.displayHost(from: currentURL)
    }

    private static func displayHost(from value: String) -> String {
        guard let components = URLComponents(string: value),
              let host = components.host,
              !host.isEmpty else {
            return ""
        }
        return host
    }

    /// 各站点的登录入口页。
    static func startURL(for site: String) -> URL {
        let fallback = URL(string: "https://www.bing.com")!
        guard let known = CookieSites.knownSite(site: site, failedURL: nil) else {
            return URL(string: "https://\(site)") ?? fallback
        }
        if known.key == CookieSites.bilibili.key {
            return URL(string: "https://passport.bilibili.com/login") ?? fallback
        }
        return URL(string: "https://accounts.google.com/ServiceLogin?continue=https%3A%2F%2Fwww.youtube.com")
            ?? fallback
    }

    private func openCurrentPageInBrowser() {
        let url = currentPageURL ?? resolvedStartURL
        NSWorkspace.shared.open(url)
    }

    // MARK: 判定、自动保存与完成

    private func beginMonitoring() {
        if let known = knownSite {
            let records = (try? NetscapeCookieFile.read(from: AppSettings.siteCookieFileURL(known.key))) ?? []
            savedSignature = CookieSites.authSignature(known, records: records)
        }
        cookieMonitor.start()
        refreshVerdict()
    }

    private func endMonitoring() {
        isFinished = true
        autoSaveTask?.cancel()
        autoSaveTask = nil
        cookieMonitor.stop()
    }

    private func cancel() {
        endMonitoring()
        onCancel()
    }

    /// 状态指示与保存共用的唯一判定。
    private func evaluate(_ cookies: [HTTPCookie]) -> CookieExportEvaluation {
        CookieSites.exportVerdict(site: site, failedURL: startURL, cookies: cookies)
    }

    private func refreshVerdict() {
        guard !isFinished else { return }
        // httpCookieStore 要求主线程使用，回调也在主队列。
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
            applyEvaluation(evaluate(cookies))
        }
    }

    private func applyEvaluation(_ evaluation: CookieExportEvaluation) {
        guard !isFinished else { return }
        verdict = evaluation.verdict
        if evaluation.verdict == .ready {
            noticeText = nil
        }
        if shouldAutoSave(evaluation) {
            scheduleAutoSave()
        } else {
            autoSaveTask?.cancel()
            autoSaveTask = nil
            autoSaveEligibleSince = nil
        }
    }

    /// 自动完成只用于能确认「真正登录」的已注册站点，且会话与磁盘上已保存的不同
    /// （已保存过同一个会话时留在页面上，让用户可以换账号或手动点「完成」）。
    private func shouldAutoSave(_ evaluation: CookieExportEvaluation) -> Bool {
        guard evaluation.verdict == .ready, let known = evaluation.knownSite else { return false }
        return CookieSites.authSignature(known, cookies: evaluation.cookies) != savedSignature
    }

    private var autoSaveIsOverdue: Bool {
        guard let since = autoSaveEligibleSince else { return false }
        return Date().timeIntervalSince(since) > Self.autoSaveMaximumWait
    }

    private func scheduleAutoSave() {
        if autoSaveEligibleSince == nil {
            autoSaveEligibleSince = Date()
        }
        // 已经等得够久：让在途的那次保存照常触发，不再被新的 cookie 变化顺延。
        if autoSaveTask != nil, autoSaveIsOverdue { return }
        autoSaveTask?.cancel()
        autoSaveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.autoSaveQuietNanoseconds)
            while !Task.isCancelled, isLoading, !autoSaveIsOverdue {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            guard !Task.isCancelled else { return }
            saveAndComplete(userInitiated: false)
        }
    }

    /// 重新读取 cookie → 判定 → 只有 ready 才写入该站点专属 jar → 回调 onComplete。
    private func saveAndComplete(userInitiated: Bool) {
        guard !isFinished, !isSaving else { return }
        isSaving = true
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
            finishSave(evaluate(cookies), userInitiated: userInitiated)
        }
    }

    private func finishSave(_ evaluation: CookieExportEvaluation, userInitiated: Bool) {
        isSaving = false
        guard !isFinished else { return }
        verdict = evaluation.verdict
        switch evaluation.verdict {
        case .ready:
            if !userInitiated, !shouldAutoSave(evaluation) { return }
            // 按站点隔离：只写入属于本站点的 cookie，文件是该站点专属的 jar（0600）。
            guard let jarKey = evaluation.jarKey else {
                noticeText = localizer.t(L.Login.saveFailed)
                return
            }
            do {
                try NetscapeCookieFile.write(
                    cookies: evaluation.cookies,
                    to: AppSettings.siteCookieFileURL(jarKey)
                )
            } catch {
                noticeText = localizer.t(L.Login.saveFailed)
                return
            }
            endMonitoring()
            onComplete()
        case .signedOut, .empty:
            guard userInitiated else { return }
            noticeText = knownSite != nil
                ? localizer.t(L.Login.finishSignInFirst)
                : localizer.t(L.Login.finishVerificationFirst)
        }
    }
}

/// 监听 WKWebView 持久 cookie 存储的变化（登录成功的那一刻 cookie 会变），
/// 只发布一个计数，不保存任何 cookie 内容。
@MainActor
final class LoginCookieMonitor: NSObject, ObservableObject, WKHTTPCookieStoreObserver {
    @Published private(set) var changeCount: Int = 0
    private var isObserving = false

    func start() {
        guard !isObserving else { return }
        isObserving = true
        WKWebsiteDataStore.default().httpCookieStore.add(self)
    }

    func stop() {
        guard isObserving else { return }
        isObserving = false
        WKWebsiteDataStore.default().httpCookieStore.remove(self)
    }

    /// 不假设系统在哪个线程回调：统一切回主线程再发布变化。
    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in
            self?.noteChange()
        }
    }

    private func noteChange() {
        guard isObserving else { return }
        changeCount &+= 1
    }
}

enum LoginWebViewCommand: Equatable {
    case back
    case reload
}

/// WKWebView 的 SwiftUI 包装。用 WKWebsiteDataStore.default()（持久存储），
/// 登录产生的 cookies 跨重启保留。
struct LoginWebView: NSViewRepresentable {
    let startURL: URL
    let loadErrorMessage: String
    @Binding var currentURL: String
    @Binding var loadError: String?
    @Binding var isLoading: Bool
    @Binding var canGoBack: Bool
    @Binding var command: LoginWebViewCommand?

    /// 桌面 Safari 的 UA：降低 Google 等站点对内嵌 WebView 的拦截概率。
    private static let safariUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

    func makeCoordinator() -> Coordinator {
        Coordinator(
            currentURL: $currentURL,
            loadError: $loadError,
            isLoading: $isLoading,
            canGoBack: $canGoBack,
            command: $command,
            loadErrorMessage: loadErrorMessage
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = Self.safariUserAgent
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.observeURL(of: webView)
        webView.load(URLRequest(url: startURL))
        return webView
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.stopObservingURL()
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.currentURL = $currentURL
        context.coordinator.loadError = $loadError
        context.coordinator.isLoading = $isLoading
        context.coordinator.canGoBack = $canGoBack
        context.coordinator.command = $command
        context.coordinator.loadErrorMessage = loadErrorMessage
        context.coordinator.consumeCommand(in: nsView)
        context.coordinator.updateNavigationState(for: nsView)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var currentURL: Binding<String>
        var loadError: Binding<String?>
        var isLoading: Binding<Bool>
        var canGoBack: Binding<Bool>
        var command: Binding<LoginWebViewCommand?>
        var loadErrorMessage: String
        private var urlObservation: NSKeyValueObservation?

        init(
            currentURL: Binding<String>,
            loadError: Binding<String?>,
            isLoading: Binding<Bool>,
            canGoBack: Binding<Bool>,
            command: Binding<LoginWebViewCommand?>,
            loadErrorMessage: String
        ) {
            self.currentURL = currentURL
            self.loadError = loadError
            self.isLoading = isLoading
            self.canGoBack = canGoBack
            self.command = command
            self.loadErrorMessage = loadErrorMessage
        }

        func consumeCommand(in webView: WKWebView) {
            guard let pendingCommand = command.wrappedValue else { return }
            switch pendingCommand {
            case .back:
                if webView.canGoBack {
                    webView.goBack()
                }
            case .reload:
                webView.reload()
            }
            command.wrappedValue = nil
            updateNavigationState(for: webView)
        }

        func updateNavigationState(for webView: WKWebView) {
            let value = webView.canGoBack
            if canGoBack.wrappedValue != value {
                canGoBack.wrappedValue = value
            }
        }

        /// 单页应用（如 YouTube）切换页面不触发 didCommit / didFinish，用 KVO 跟踪真实地址，
        /// 地址变化同时触发登录状态复查。
        func observeURL(of webView: WKWebView) {
            urlObservation = webView.observe(\.url, options: [.new]) { [weak self] _, change in
                // 新地址随通知一起取出（URL 是值类型），再切回主线程更新界面。
                let value: String = (change.newValue ?? nil)?.absoluteString ?? ""
                Task { @MainActor [weak self] in
                    self?.publishURL(value)
                }
            }
        }

        func stopObservingURL() {
            urlObservation?.invalidate()
            urlObservation = nil
        }

        private func publishURL(_ value: String) {
            if currentURL.wrappedValue != value {
                currentURL.wrappedValue = value
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            isLoading.wrappedValue = true
            loadError.wrappedValue = nil
            updateNavigationState(for: webView)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            isLoading.wrappedValue = true
            publishURL(webView.url?.absoluteString ?? "")
            loadError.wrappedValue = nil
            updateNavigationState(for: webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoading.wrappedValue = false
            publishURL(webView.url?.absoluteString ?? "")
            updateNavigationState(for: webView)
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            reportLoadFailure(error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            reportLoadFailure(error)
        }

        /// 登录流程的重定向会频繁打断在途请求（NSURLErrorCancelled），不算失败。
        private func reportLoadFailure(_ error: Error) {
            isLoading.wrappedValue = false
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            loadError.wrappedValue = loadErrorMessage
        }

        /// 弹窗 / target=_blank：直接在当前 webView 里打开，不创建新窗口。
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }
    }
}
