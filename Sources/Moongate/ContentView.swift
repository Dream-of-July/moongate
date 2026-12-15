import AppKit
import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

/// 根级 sheet。同一个窗口一次只呈现一张；其余请求排队，前一张收起后按 `presentationOrder` 接上。
enum RootSheet: String, Identifiable, CaseIterable {
    case login
    case dependencySetup
    /// 一个等着识别的任务要用本机识别：能力面板开在主窗口上。
    case localRecognition

    var id: String { rawValue }

    /// 多个请求同时存在时的呈现顺序。欢迎页已退役：下载组件在第一次下载时由 App 自己准备。
    static let presentationOrder: [RootSheet] = [.login, .dependencySetup, .localRecognition]
}

/// 主窗口根视图：浏览窗口 + 根级 sheet 路由。
///
/// 登录和组件窗都只在这里呈现；浏览窗口通过 `ViewModel` 的方法发起，不自己再挂一份。
/// 新建下载走浏览窗口自己的添加浮层（`AddRequests`）。
struct ContentView: View {
    @ObservedObject var model: ViewModel
    @EnvironmentObject private var localizer: Localizer
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    /// 资料库模型由根视图持有，生命周期与主窗口一致。
    @StateObject private var libraryWorkspace: LibraryWorkspaceModel
    /// 当前真正呈现的那一张 sheet；请求状态在 `ViewModel` 里。
    @State private var presentedSheet: RootSheet?
    @State private var didRequestNotificationAuthorization = false

    init(model: ViewModel) {
        self.model = model
        self._libraryWorkspace = StateObject(wrappedValue: LibraryWorkspaceModel(model: model))
    }

    var body: some View {
        BrowseShell(model: model, workspace: libraryWorkspace, localizer: localizer)
            .frame(minWidth: 980, minHeight: 560)
            .onAppear {
                MainWindowPresenter.shared.registerSceneOpener { openWindow(id: "main") }
                model.onAppear()
                reconcileSheets()
                // After the window's restoration has seen the request and left
                // the choice to it (`BrowseSceneRestoration`).
                DispatchQueue.main.async { selectPendingLibraryItem() }
            }
            .onReceive(NotificationCenter.default.publisher(for: AppWorkspaceCommand.showLibraryItemRequested)) { _ in
                selectPendingLibraryItem()
            }
            .onChange(of: libraryWorkspace.isLoaded) {
                DispatchQueue.main.async { selectPendingLibraryItem() }
            }
            .onReceive(NotificationCenter.default.publisher(for: MainWindowPresenter.didShow)) { _ in
                // 窗口回来时补上还没呈现的请求：请求状态没有变化时，onChange 不会再触发。
                reconcileSheets()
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
            .onChange(of: model.showDependencySetup) { reconcileSheets() }
            .onChange(of: model.localRecognitionTaskSetupID) { reconcileSheets() }
            .onChange(of: model.loginSite) { reconcileSheets() }
            .onChange(of: presentedSheet) { oldValue, newValue in
                sheetDidChange(from: oldValue, to: newValue)
            }
            .sheet(item: $presentedSheet, onDismiss: { reconcileSheets() }) { sheet in
                // 不指定 presentationSizing：系统默认让 sheet 跟着内容高度变（组件窗的进度区出现 / 收起）。
                // 改成 .fitted 反而只更新尺寸上下限、窗口不动。
                sheetContent(for: sheet)
            }
    }

    // MARK: - Sheet 路由

    private func isRequested(_ sheet: RootSheet) -> Bool {
        switch sheet {
        case .login:
            return model.loginSite != nil
        case .dependencySetup:
            return model.showDependencySetup
        case .localRecognition:
            return model.localRecognitionTaskSetupID != nil
        }
    }

    private func nextSheet() -> RootSheet? {
        RootSheet.presentationOrder.first { isRequested($0) }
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
        presentedSheet = nextSheet()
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
        case .localRecognition:
            model.localRecognitionTaskSetupID = nil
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
        case .localRecognition:
            if let queueID = model.localRecognitionTaskSetupID {
                // A different task asking while the sheet is up gets its own sheet state.
                LocalRecognitionTaskSetupSheet(model: model, queueID: queueID)
                    .id(queueID)
                    .environmentObject(localizer)
            }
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
