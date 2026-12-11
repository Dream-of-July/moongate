import AppKit
import MoongateCore
import SwiftUI
import UserNotifications

@main
struct MoongateApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model: ViewModel
    // 0.7 i18n：运行时界面语言切换器。持久化权威是 AppSettings.appLanguage，运行时权威是 localizer。
    @StateObject private var localizer: Localizer

    init() {
        // SEC-CRED-001：在任何 AppSettings.load()（ViewModel/Localizer 初始化即会触发）之前注入
        // Keychain 凭证存储，旧版 settings.json 里的明文 Token 会在首次加载时迁移进 Keychain 并从磁盘抹除。
        AppSettings.credentialStore = KeychainCredentialStore()
        _model = StateObject(wrappedValue: ViewModel())
        _localizer = StateObject(wrappedValue: Localizer(
            language: AppLanguage(rawValue: ViewModel.persistedAppLanguage) ?? .auto))
    }

    var body: some Scene {
        // Window（非 WindowGroup）：单窗口；⌘N 在这里是「新建下载」，不会创建第二个窗口。
        Window(localizer.t(L.App.title), id: "main") {
            ContentView(model: model)
                .environmentObject(localizer)
                .background(WindowAccessor(model: model, localizer: localizer))
                .onAppear {
                    appDelegate.model = model
                    appDelegate.localizer = localizer
                }
        }
        .defaultSize(width: 1180, height: 760)
        .windowResizability(.contentMinSize)
        .commands {
            // App 菜单：检查更新…、设置…（⌘,）
            CommandGroup(after: .appInfo) {
                CheckForUpdatesCommandButton(
                    title: localizer.t(L.App.checkForUpdatesCommand),
                    updater: model.updater
                )
            }
            CommandGroup(replacing: .appSettings) {
                SettingsCommandButton(title: localizer.t(L.App.settingsMenu), model: model)
            }
            // 文件：新建下载…（⌘N）、粘贴链接（⇧⌘V）、全部开始
            CommandGroup(after: .newItem) {
                WorkspaceCommandButton(
                    title: localizer.t(L.App.newDownloadMenu),
                    command: AppWorkspaceCommand.newDownloadRequested,
                    key: "n",
                    modifiers: .command,
                    opensMainWindow: true,
                    isEnabled: !rootFlowIsBusy
                )

                WorkspaceCommandButton(
                    title: localizer.t(L.App.pasteLinksCommand),
                    command: AppWorkspaceCommand.pasteLinksRequested,
                    key: "v",
                    modifiers: [.command, .shift],
                    opensMainWindow: true,
                    isEnabled: !rootFlowIsBusy
                )

                Divider()

                StartAllCommandButton(title: localizer.t(L.Library.startAll), queue: model.queue)

                Divider()

                WorkspaceCommandButton(
                    title: localizer.t(L.Library.findOnDiskMenu),
                    command: AppWorkspaceCommand.findVideosOnDiskRequested,
                    opensMainWindow: true,
                    isEnabled: !rootFlowIsBusy
                )

                WorkspaceCommandButton(
                    title: localizer.t(L.Library.restoreFromBackupMenu),
                    command: AppWorkspaceCommand.restoreFromBackupRequested,
                    opensMainWindow: true,
                    isEnabled: !rootFlowIsBusy
                )
            }
            // 编辑：查找（⌘F）聚焦资料库搜索
            CommandGroup(after: .pasteboard) {
                Divider()
                WorkspaceCommandButton(
                    title: localizer.t(L.App.findCommand),
                    command: AppWorkspaceCommand.searchRequested,
                    key: "f",
                    modifiers: .command,
                    opensMainWindow: false,
                    isEnabled: !rootFlowIsBusy
                )
            }
            // 显示：系统标准的显示/隐藏边栏（⌃⌘S）与检查器（⌃⌘I），窗口里没有对应部件时自动置灰。
            SidebarCommands()
            InspectorCommands()
        }

        // 设置是独立窗口，设置项即时生效，没有「完成」按钮。
        // 这里沿用 Window 场景而不是 Settings 场景：登录和组件安装要在设置窗口关闭后接着弹出，
        // 更新界面出现前也要先把它收起，这两件事都依赖 dismissWindow(id:) 与内容的 onDisappear。
        Window(localizer.t(L.App.settingsWindowTitle), id: "settings") {
            SettingsView(model: model)
                .environmentObject(localizer)
                .onDisappear {
                    // 关闭设置窗口：复位 showSettings 并消费挂起动作（登录 / 组件安装）。
                    model.showSettings = false
                    model.consumePendingSettingsActions()
                }
        }
        .defaultSize(width: 820, height: 640)
        .windowResizability(.contentSize)
    }

    /// 欢迎页、登录或组件安装正占着主窗口时，新建下载和查找都没有意义。
    private var rootFlowIsBusy: Bool {
        model.showOnboarding || model.showDependencySetup || model.loginSite != nil
    }
}

// MARK: - 菜单命令

/// 发给主窗口的命令（新建下载、粘贴链接、查找、找回视频、从备份恢复）。
private struct WorkspaceCommandButton: View {
    let title: String
    let command: Notification.Name
    var key: KeyEquivalent?
    var modifiers: EventModifiers = .command
    /// 主窗口被关掉时先把它带回来。
    let opensMainWindow: Bool
    let isEnabled: Bool
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(title) {
            if opensMainWindow {
                if AppWorkspaceCommand.libraryCommands.contains(command) {
                    AppWorkspaceCommand.pendingLibraryCommand = command
                } else {
                    AppWorkspaceCommand.pendingNewDownloadRequest = true
                }
                openWindow(id: "main")
            }
            // 主窗口刚被重新打开时，它的内容要到下一轮才开始监听，所以晚一拍再发。
            let name: Notification.Name = command
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: name, object: nil)
            }
        }
        .keyboardShortcut(key.map { KeyboardShortcut($0, modifiers: modifiers) })
        .disabled(!isEnabled)
    }
}

/// 「设置…」：直接打开（或带到最前）设置窗口，主窗口关着也能用。
private struct SettingsCommandButton: View {
    let title: String
    let model: ViewModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(title) {
            model.showSettings = true
            openWindow(id: "settings")
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}

/// 「检查更新…」：交给 Sparkle；它正忙时置灰。
private struct CheckForUpdatesCommandButton: View {
    let title: String
    @ObservedObject var updater: UpdateService

    var body: some View {
        Button(title) {
            updater.checkForUpdates()
        }
        .disabled(!updater.canCheckForUpdates)
    }
}

/// 「全部开始」：有还没开始或已暂停的任务时可用（与资料库的 hasWaitingTasks 同口径）。
private struct StartAllCommandButton: View {
    let title: String
    @ObservedObject var queue: QueueManager

    var body: some View {
        Button(title) {
            NotificationCenter.default.post(name: AppWorkspaceCommand.startAllRequested, object: nil)
        }
        .disabled(!hasWaitingTasks)
    }

    private var hasWaitingTasks: Bool {
        queue.items.contains { item in
            item.isDeferredDraft || (item.isPaused && item.stage != .cancelling)
        }
    }
}

/// 关窗 / 退出确认文案：队列里有未到终态（含已暂停）的任务时给出提示，否则返回 nil。
@MainActor
private func abortConfirmationMessage(for model: ViewModel, localizer: Localizer) -> String? {
    let count = model.queue.openTaskCount
    guard count > 0 else { return nil }
    let paused = model.queue.pausedOpenTaskCount
    if paused > 0 {
        return localizer.t(L.App.abortPausedTasks, count, paused)
    }
    return localizer.t(L.App.abortRunningTasks, count)
}

/// 关窗 / 退出前的确认弹窗。返回 true 表示用户选择中止。
@MainActor
private func confirmAbortDownload(message: String, localizer: Localizer) -> Bool {
    let alert = NSAlert()
    alert.messageText = message
    alert.informativeText = localizer.t(L.App.abortInformativeText)
    alert.alertStyle = .warning
    alert.addButton(withTitle: localizer.t(L.App.keepTasks))
    alert.addButton(withTitle: localizer.t(L.App.abortTasks))
    return alert.runModal() == .alertSecondButtonReturn
}

/// 中止队列所有进行中的任务。
@MainActor
private func abortAllTasks(_ model: ViewModel) {
    for item in model.queue.items {
        model.queue.cancel(item.id)
    }
}

/// 把 window.delegate 接到 Coordinator，下载中点关闭按钮时先确认。
struct WindowAccessor: NSViewRepresentable {
    let model: ViewModel
    let localizer: Localizer

    func makeCoordinator() -> Coordinator { Coordinator(model: model, localizer: localizer) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            view.window?.delegate = context.coordinator
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let window = nsView.window, window.delegate !== context.coordinator {
                window.delegate = context.coordinator
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSWindowDelegate {
        private let model: ViewModel
        private let localizer: Localizer

        init(model: ViewModel, localizer: Localizer) {
            self.model = model
            self.localizer = localizer
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard let message = abortConfirmationMessage(for: model, localizer: localizer) else { return true }
            guard confirmAbortDownload(message: message, localizer: localizer) else { return false }
            abortAllTasks(model)
            return true
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: ViewModel?
    weak var localizer: Localizer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 凭证/登录隔离的启动维护：把旧的全局 cookies.txt 拆分到按站点隔离的 jar，然后删除旧文件。
        // 尽力而为，失败不阻塞启动（旧文件仍在，下次再试）。
        CookieMigration.migrateGlobalToPerSite(
            legacyGlobal: AppSettings.cookieFileURL,
            cookieDirectory: AppSettings.cookieDirectory
        )
    }

    /// 请求「下载完成」通知 + 提示音所需的系统授权。由主窗口在第一次出现下载任务时调用，
    /// 而不是一启动就弹；系统只会询问一次，之后静默复用结果。
    /// 没有授权时 UNUserNotificationCenter.add(_:) 会被系统静默丢弃。
    /// 仅在打包为 .app（有 bundle id）时请求，避免 `swift run` / 单元测试等无 main bundle 的环境下
    /// `UNUserNotificationCenter.current()` 触发 NSInternalInconsistencyException 崩溃。
    static func requestCompletionNotificationAuthorization() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error {
                NSLog("Moongate: notification permission request failed: \(error.localizedDescription)")
            } else if !granted {
                NSLog("Moongate: completion notifications are not allowed; only the in-app sound will play.")
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, let localizer, let message = abortConfirmationMessage(for: model, localizer: localizer) else {
            return .terminateNow
        }
        guard confirmAbortDownload(message: message, localizer: localizer) else { return .terminateCancel }
        abortAllTasks(model)
        return .terminateNow
    }
}
