import AppKit
import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

/// 根级 sheet。同一个窗口一次只呈现一张；其余请求排队，前一张收起后按 `presentationOrder` 接上。
enum RootSheet: String, Identifiable, CaseIterable {
    case login
    case dependencySetup
    case onboarding
    case newDownload

    var id: String { rawValue }

    /// 多个请求同时存在时的呈现顺序：修复流程（登录、组件）先于欢迎页和新建下载。
    static let presentationOrder: [RootSheet] = [.login, .dependencySetup, .onboarding, .newDownload]
}

/// 主窗口根视图：资料库 + 根级 sheet 路由。
///
/// 登录、新建下载、组件安装和欢迎页都只在这里呈现；资料库通过 `ViewModel` 的方法或
/// `AppWorkspaceCommand` 通知发起，不自己再挂一份。
struct ContentView: View {
    @ObservedObject var model: ViewModel
    @EnvironmentObject private var localizer: Localizer
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    /// 资料库模型由根视图持有，生命周期与主窗口一致。
    @StateObject private var libraryWorkspace: LibraryWorkspaceModel
    /// 「新建下载」的呈现请求；其余 sheet 的请求状态在 `ViewModel` 里。
    @State private var wantsNewDownload = false
    /// 当前真正呈现的那一张 sheet。
    @State private var presentedSheet: RootSheet?
    @State private var didRequestNotificationAuthorization = false

    init(model: ViewModel) {
        self.model = model
        self._libraryWorkspace = StateObject(wrappedValue: LibraryWorkspaceModel(model: model))
    }

    var body: some View {
        mainWindow
            .frame(minWidth: 980, minHeight: 560)
            .onAppear {
                MainWindowPresenter.shared.registerSceneOpener { openWindow(id: "main") }
                model.onAppear()
                reconcileSheets()
                if AppWorkspaceCommand.pendingNewDownloadRequest {
                    requestNewDownload()
                }
                selectPendingLibraryItem()
            }
            .onReceive(NotificationCenter.default.publisher(for: AppWorkspaceCommand.showLibraryItemRequested)) { _ in
                selectPendingLibraryItem()
            }
            .onChange(of: libraryWorkspace.isLoaded) { selectPendingLibraryItem() }
            .onReceive(NotificationCenter.default.publisher(for: MainWindowPresenter.didShow)) { _ in
                // 窗口回来时补上还没呈现的请求：请求状态没有变化时，onChange 不会再触发。
                reconcileSheets()
            }
            .onReceive(NotificationCenter.default.publisher(for: AppWorkspaceCommand.newDownloadRequested)) { _ in
                requestNewDownload()
            }
            .onReceive(NotificationCenter.default.publisher(for: AppWorkspaceCommand.pasteLinksRequested)) { _ in
                // Sheet 打开时会自己读剪贴板里的链接；已经打开时由 sheet 追加。
                requestNewDownload()
            }
            .onReceive(model.queue.$items) { items in
                requestNotificationAuthorizationIfNeeded(hasTasks: !items.isEmpty)
            }
            .onChange(of: model.showSettings) { _, show in
                // 设置是独立窗口：showSettings 驱动窗口的打开/关闭，
                // 挂起动作（登录 / 组件）在设置窗口 onDisappear 时消费。
                if show {
                    openWindow(id: "settings")
                } else {
                    dismissWindow(id: "settings")
                }
            }
            .onChange(of: model.settingsWindowRequest) {
                // 设置窗口已经开着但被挡在主窗口后面时，showSettings 不会再变；
                // 每次请求都 openWindow 一次，把它带到最前。
                openWindow(id: "settings")
            }
            .onChange(of: model.showOnboarding) { reconcileSheets() }
            .onChange(of: model.showDependencySetup) { reconcileSheets() }
            .onChange(of: model.loginSite) { reconcileSheets() }
            .onChange(of: presentedSheet) { oldValue, newValue in
                sheetDidChange(from: oldValue, to: newValue)
            }
            .sheet(item: $presentedSheet, onDismiss: { reconcileSheets() }) { sheet in
                sheetContent(for: sheet)
                    .sheetFollowsContentHeight()
            }
    }

    @ViewBuilder
    private var mainWindow: some View {
        if MainWindowChoice.usesBrowseShell {
            BrowseShell(model: model, workspace: libraryWorkspace, localizer: localizer)
        } else {
            LibraryWorkspaceView(model: model, workspace: libraryWorkspace)
        }
    }

    // MARK: - Sheet 路由

    private func isRequested(_ sheet: RootSheet) -> Bool {
        switch sheet {
        case .login:
            return model.loginSite != nil
        case .dependencySetup:
            return model.showDependencySetup
        case .onboarding:
            return model.showOnboarding
        case .newDownload:
            return wantsNewDownload
        }
    }

    private func requestNewDownload() {
        // The browse window adds through its own popover (AddRequests).
        guard !MainWindowChoice.usesBrowseShell else { return }
        AppWorkspaceCommand.pendingNewDownloadRequest = false
        wantsNewDownload = true
        if presentedSheet == nil {
            presentedSheet = nextSheet(includingNewDownload: true)
        }
    }

    private func nextSheet(includingNewDownload: Bool) -> RootSheet? {
        for sheet in RootSheet.presentationOrder {
            if sheet == .newDownload {
                if includingNewDownload || wantsNewDownload { return sheet }
            } else if isRequested(sheet) {
                return sheet
            }
        }
        return nil
    }

    /// 让呈现状态跟上请求状态：请求撤销就收起；空闲时呈现下一张。
    /// 已有一张在场时不抢占，等它收起后（onDismiss）再接上，任何请求都不会丢。
    private func reconcileSheets() {
        if let current = presentedSheet {
            if !isRequested(current) {
                presentedSheet = nil
            }
            return
        }
        presentedSheet = nextSheet(includingNewDownload: false)
    }

    /// Sheet 自己收起（取消按钮、`dismiss()`）时，把对应的请求一并清掉，避免它马上又弹出来。
    private func sheetDidChange(from oldValue: RootSheet?, to newValue: RootSheet?) {
        guard let closed = oldValue, closed != newValue else { return }
        switch closed {
        case .login:
            // 任何关闭途径都走 cancelLogin()，一并清掉等待登录的重试状态。
            if model.loginSite != nil { model.cancelLogin() }
        case .dependencySetup:
            if model.showDependencySetup { model.closeDependencySetup() }
        case .onboarding:
            if model.showOnboarding { model.showOnboarding = false }
        case .newDownload:
            wantsNewDownload = false
        }
    }

    @ViewBuilder
    private func sheetContent(for sheet: RootSheet) -> some View {
        switch sheet {
        case .login:
            loginSheet
        case .dependencySetup:
            DependencySetupSheet(model: model)
                .environmentObject(localizer)
        case .onboarding:
            DownloadFirstOnboardingView(model: model)
                .environmentObject(localizer)
        case .newDownload:
            RootNewDownloadSheet(model: model)
                .environmentObject(localizer)
        }
    }

    @ViewBuilder
    private var loginSheet: some View {
        if let site = model.loginSite {
            LoginSheet(
                site: site,
                startURL: model.loginStartURL,
                onComplete: { model.loginCompleted() },
                onCancel: { model.cancelLogin() }
            )
            .environmentObject(localizer)
        }
    }

    // MARK: - 完成通知

    /// 资料库还没读完时先留着，`isLoaded` 变化后再来一次。
    private func selectPendingLibraryItem() {
        guard libraryWorkspace.isLoaded, let itemID = AppWorkspaceCommand.pendingLibraryItemID else { return }
        AppWorkspaceCommand.pendingLibraryItemID = nil
        libraryWorkspace.selectItemFromNotification(itemID)
    }

    /// 第一次有下载任务时才请求「下载完成」通知权限，而不是一启动就弹系统对话框。
    private func requestNotificationAuthorizationIfNeeded(hasTasks: Bool) {
        guard hasTasks, !didRequestNotificationAuthorization else { return }
        didRequestNotificationAuthorization = true
        AppDelegate.requestCompletionNotificationAuthorization()
    }
}
