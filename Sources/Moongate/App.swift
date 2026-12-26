import AppKit
import MoongateCore
import MoongateRemoteHost
import SwiftUI
import UserNotifications

@main
struct MoongateApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model: ViewModel
    // 0.7 i18n：运行时界面语言切换器。持久化权威是 AppSettings.appLanguage，运行时权威是 localizer。
    @StateObject private var localizer: Localizer
    /// The iPhone connection. Off until a phone is paired; see `RemoteHostController`.
    @StateObject private var remote = RemoteHostController()

    init() {
        // SEC-CRED-001：在任何 AppSettings.load()（ViewModel/Localizer 初始化即会触发）之前注入
        // Keychain 凭证存储，旧版 settings.json 里的明文 Token 会在首次加载时迁移进 Keychain 并从磁盘抹除。
        AppSettings.credentialStore = KeychainCredentialStore()
        // Only the running app writes the log file; tests and the CLI log to the system log alone.
        DiagnosticLog.shared.enableFileLogging(
            in: AppSettings.supportDirectory.appendingPathComponent("logs", isDirectory: true)
        )
        _model = StateObject(wrappedValue: ViewModel(components: .standard()))
        _localizer = StateObject(wrappedValue: Localizer(
            language: AppLanguage(rawValue: ViewModel.persistedAppLanguage) ?? .auto))
    }

    var body: some Scene {
        // Window（非 WindowGroup）：单窗口；⌘N 在这里是「新建下载」，不会创建第二个窗口。
        Window(localizer.t(L.App.title), id: "main") {
            ContentView(model: model)
                .environmentObject(localizer)
                .environmentObject(remote)
                // Dark like every window of the app: `AppAppearance`.
                .background(WindowAccessor())
                .onAppear {
                    appDelegate.model = model
                    appDelegate.localizer = localizer
                    appDelegate.remote = remote
                }
        }
        .defaultSize(width: 1180, height: 760)
        .windowResizability(.contentMinSize)
        .commands {
            // App 菜单：关于月之门（系统关于面板，带构建标记）、检查更新…、设置…（⌘,）
            CommandGroup(replacing: .appInfo) {
                Button(localizer.t(L.App.aboutMenu)) { AboutPanel.show() }
                CheckForUpdatesCommandButton(
                    title: localizer.t(L.App.checkForUpdatesCommand),
                    model: model
                )
            }
            CommandGroup(replacing: .appSettings) {
                SettingsCommandButton(title: localizer.t(L.App.settingsMenu), model: model)
            }
            // 文件：新建下载…（⌘N）、导入视频…（⇧⌘I）｜关闭（系统）｜共享…、导出 ▸｜全部开始｜
            // 找回磁盘上的视频…、从备份恢复…。加视频的放在一起，维护命令放最后。
            // ⌘N 本来就读剪贴板（浮层开着时把新链接加进去），所以没有单独的「粘贴链接」。
            CommandGroup(after: .newItem) {
                WorkspaceCommandButton(
                    title: localizer.t(L.App.newDownloadMenu),
                    command: AppWorkspaceCommand.newDownloadRequested,
                    key: "n",
                    modifiers: .command,
                    opensMainWindow: true,
                    isEnabled: !rootFlowIsBusy
                )
                ImportVideosMenuItem(localizer: localizer)
            }
            CommandGroup(after: .importExport) {
                BrowseShareExportMenuItems(localizer: localizer)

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
                    opensMainWindow: true,
                    isEnabled: !rootFlowIsBusy,
                    // In the player window Find searches its transcript.
                    inPlayerWindow: { $0.presentSearch() }
                )
            }
            // 显示：系统标准的显示/隐藏边栏（⌃⌘S）；主窗口自带的显示菜单项（含检查器 ⌥⌘I）和「视频」菜单。
            SidebarCommands()
            BrowseCommands(localizer: localizer)
            // 帮助：没有帮助手册（包里没有 CFBundleHelpBookName），系统那项「月之门 帮助」点了没反应，
            // 所以整组换掉，只留三项：导出诊断…、版本说明、GitHub 页面。
            CommandGroup(replacing: .help) {
                Button(localizer.t(L.Diagnostics.exportMenu)) {
                    DiagnosticsExporter.run(model: model)
                }
                Divider()
                Button(localizer.t(L.Update.openReleases)) { model.updater.openReleasesPage() }
                Button(localizer.t(L.App.gitHubPageMenu)) { model.updater.openRepoPage() }
            }
        }

        // 设置是独立窗口，设置项即时生效，没有「完成」按钮。
        // 这里沿用 Window 场景而不是 Settings 场景：登录和组件安装要在设置窗口关闭后接着弹出，
        // 更新界面出现前也要先把它收起，这两件事都依赖 dismissWindow(id:) 与内容的 onDisappear。
        Window(localizer.t(L.App.settingsWindowTitle), id: "settings") {
            SettingsView(model: model)
                .environmentObject(localizer)
                .environmentObject(remote)
                .onDisappear {
                    // 关闭设置窗口：复位 showSettings 并消费挂起动作（登录 / 组件安装）。
                    model.showSettings = false
                    model.consumePendingSettingsActions()
                }
        }
        // 和 SettingsView 的 frame 同一组数：宽度固定，高度 480–720。
        .defaultSize(width: Layout.settingsWidth, height: Layout.settingsIdealHeight)
        .windowResizability(.contentSize)

        // The one window every video plays in (`PlayerWindowModel`): no title
        // bar over the picture, no toolbar, the content under the window's
        // buttons. It opens only when something plays, never at launch, and
        // its frame is kept by the window itself (`PlayerWindowAccessor`).
        Window(localizer.t(L.Playback.windowTitle), id: PlayerWindowScene.id) {
            PlayerWindowRoot(model: model, playerWindow: .shared)
                .environmentObject(localizer)
        }
        .windowStyle(.titleBar)
        .windowResizability(.contentMinSize)
        // As an auxiliary window, SwiftUI's default for this scene, the system
        // refuses to take it out of full screen again.
        .windowManagerRole(.principal)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        .defaultWindowPlacement { _, context in
            let frame = PlayerWindowModel.shared.placement(in: context.defaultDisplay.visibleRect)
            return WindowPlacement(frame.origin, size: frame.size)
        }
    }

    /// 登录、组件安装或本机识别面板正占着主窗口时，新建下载和查找都没有意义。
    private var rootFlowIsBusy: Bool {
        model.showDependencySetup || model.loginSite != nil || model.localRecognitionTaskSetupID != nil
    }
}

// MARK: - 菜单命令

/// 发给主窗口的命令（新建下载、查找、找回视频、从备份恢复）。
private struct WorkspaceCommandButton: View {
    let title: String
    let command: Notification.Name
    var key: KeyEquivalent?
    var modifiers: EventModifiers = .command
    /// 主窗口被隐藏或最小化时先把它带回来。
    let opensMainWindow: Bool
    let isEnabled: Bool
    /// 播放器窗口在最前时改做这件事，不去主窗口。
    var inPlayerWindow: ((PlayerWindowModel) -> Void)? = nil
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.browseCommandTarget) private var target

    var body: some View {
        Button(title) {
            if let inPlayerWindow, let player = target?.player {
                inPlayerWindow(player)
                return
            }
            if opensMainWindow {
                if AppWorkspaceCommand.libraryCommands.contains(command) {
                    AppWorkspaceCommand.pendingLibraryCommand = command
                } else if command == AppWorkspaceCommand.newDownloadRequested {
                    AppWorkspaceCommand.pendingNewDownloadRequest = true
                }
                MainWindowPresenter.shared.registerSceneOpener { openWindow(id: "main") }
                MainWindowPresenter.shared.show()
            }
            // 主窗口刚被带回来时，它的内容要到下一轮才准备好，所以晚一拍再发。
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

/// 「检查更新…」：交给 Sparkle；它正忙时置灰。还有任务没完成时和设置里的按钮一样先不检查，
/// 并打开设置的更新区说明原因。
private struct CheckForUpdatesCommandButton: View {
    let title: String
    let model: ViewModel
    @ObservedObject private var updater: UpdateService
    @Environment(\.openWindow) private var openWindow

    init(title: String, model: ViewModel) {
        self.title = title
        self.model = model
        self._updater = ObservedObject(wrappedValue: model.updater)
    }

    var body: some View {
        Button(title) {
            guard !updater.blockInstallDueToOpenTasks(count: model.queue.openTaskCount) else {
                model.openSettings(paneID: SettingsPane.general.rawValue)
                openWindow(id: "settings")
                return
            }
            updater.checkForUpdates()
        }
        .disabled(!updater.canCheckForUpdates)
    }
}

/// 系统关于面板：版本之外加上构建标记和随 App 分发的开源组件，替代设置里撤掉的「关于」页。
@MainActor
enum AboutPanel {
    static func show() {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
        let provenance = BuildProvenance.current
        if let label = aboutVersionLabel(provenance) {
            options[.version] = label
        }
        let bundledRuntime = Bundle.main.resourceURL?
            .appendingPathComponent("asr/runtime/whisper-cli", isDirectory: false)
        let bundlesWhisper = bundledRuntime.map { FileManager.default.isExecutableFile(atPath: $0.path) } ?? false
        options[.credits] = credits(creditLines(bundlesWhisperRuntime: bundlesWhisper))
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    /// 括号里的那一段：构建号，有构建标记时再接上它。没有标记的本地构建用系统默认写法。
    nonisolated static func aboutVersionLabel(_ provenance: BuildProvenance) -> String? {
        guard let marker = provenance.displayLabel else { return nil }
        return "\(provenance.build) · \(marker)"
    }

    /// What the app ships that asks to be named: Sparkle always, whisper.cpp
    /// only in a build that carries its runtime. dav1d and the downloaded
    /// components are not shipped, so they are not listed.
    nonisolated static func creditLines(bundlesWhisperRuntime: Bool) -> [String] {
        var lines = ["Sparkle · MIT License"]
        if bundlesWhisperRuntime { lines.append("whisper.cpp · MIT License") }
        return lines
    }

    private static func credits(_ lines: [String]) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        return NSAttributedString(string: lines.joined(separator: "\n"), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ])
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

/// 退出确认的两句话：队列里有未到终态（含已暂停）的任务，或识别模型还在下载时给出，否则为 nil。
/// 任务优先说；模型也在下载时，补充说明里再加一句下载会怎样。
struct QuitConfirmation: Equatable {
    let message: String
    let informativeText: String

    static func make(
        openTasks: Int,
        pausedTasks: Int,
        modelDownloading: Bool,
        language: ResolvedLanguage
    ) -> QuitConfirmation? {
        let downloadNote = LocalizedStrings.string(L.App.abortModelDownloadInformativeText, language: language)
        guard openTasks > 0 else {
            guard modelDownloading else { return nil }
            return QuitConfirmation(
                message: LocalizedStrings.string(L.App.abortModelDownload, language: language),
                informativeText: downloadNote
            )
        }
        let message = pausedTasks > 0
            ? LocalizedStrings.format(L.App.abortPausedTasks, language: language, [openTasks, pausedTasks])
            : LocalizedStrings.format(L.App.abortRunningTasks, language: language, [openTasks])
        var informative = LocalizedStrings.string(L.App.abortInformativeText, language: language)
        if modelDownloading {
            informative += (language == .en ? " " : "") + downloadNote
        }
        return QuitConfirmation(message: message, informativeText: informative)
    }
}

@MainActor
private func quitConfirmation(for model: ViewModel, localizer: Localizer) -> QuitConfirmation? {
    QuitConfirmation.make(
        openTasks: model.queue.openTaskCount,
        pausedTasks: model.queue.pausedOpenTaskCount,
        // 下载到一半退出不会丢：已经下好的部分留着，下次接着下。但得先问一句。
        modelDownloading: LocalRecognitionModelDownload.shared.isRunning,
        language: localizer.resolved
    )
}

/// 退出前的确认弹窗。返回 true 表示用户选择退出。
/// "取消"在前，回车落在它上面；"退出"标为破坏性。NSAlert 只在取消按钮
/// 叫"Cancel"时才把 Esc 交给它，中文标题拿不到，所以弹窗期间自己把 Esc
/// 接到"取消"上：Esc 和回车都不会退出。
@MainActor
private func confirmAbortDownload(_ confirmation: QuitConfirmation, localizer: Localizer) -> Bool {
    let alert = NSAlert()
    alert.messageText = confirmation.message
    alert.informativeText = confirmation.informativeText
    alert.alertStyle = .warning
    let cancel = alert.addButton(withTitle: localizer.t(L.Common.cancel))
    let quit = alert.addButton(withTitle: localizer.t(L.App.abortTasks))
    quit.hasDestructiveAction = true
    let escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        guard event.keyCode == 53, event.window === alert.window else { return event }
        cancel.performClick(nil)
        return nil
    }
    defer { if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) } }
    return alert.runModal() == .alertSecondButtonReturn
}

/// 中止队列所有进行中的任务。
@MainActor
private func abortAllTasks(_ model: ViewModel) {
    for item in model.queue.items {
        model.queue.cancel(item.id)
    }
}

/// 把 window.delegate 接到 Coordinator：关闭按钮只隐藏主窗口，任务继续进行。
struct WindowAccessor: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window { context.coordinator.adopt(window) }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let window = nsView.window, window.delegate !== context.coordinator {
                context.coordinator.adopt(window)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSWindowDelegate {
        private let presenter = MainWindowPresenter.shared

        func adopt(_ window: NSWindow) {
            window.delegate = self
            presenter.attach(window)
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            // 有弹窗挂着时不隐藏，免得把没做完的步骤一起藏起来。
            if sender.attachedSheet == nil { presenter.hide() }
            return false
        }

        func windowWillEnterFullScreen(_ notification: Notification) {
            presenter.windowWillEnterFullScreen()
        }

        func windowDidEnterFullScreen(_ notification: Notification) {
            presenter.windowDidEnterFullScreen()
        }

        func windowDidFailToEnterFullScreen(_ window: NSWindow) {
            presenter.windowDidExitFullScreen()
        }

        func windowWillExitFullScreen(_ notification: Notification) {
            presenter.windowWillExitFullScreen()
        }

        func windowDidExitFullScreen(_ notification: Notification) {
            presenter.windowDidExitFullScreen()
        }

        func windowDidFailToExitFullScreen(_ window: NSWindow) {
            presenter.windowDidFailToExitFullScreen()
        }
    }
}

/// D2 (12-16): every window of the app is dark, whatever the system's
/// appearance, as HIG allows an app made for watching video: the main
/// window, the player window, Settings, the About panel, Sparkle's update
/// windows, alerts and the open and save panels. Set once on the app at
/// launch, before SwiftUI makes the first window, so none ever draws a
/// light frame; windows, sheets, popovers and menus inherit it from AppKit,
/// so nothing else sets an appearance. (The main window alone was dark
/// before: its own appearance did not last, as SwiftUI resets it from the
/// scene, and the scene's color scheme preference reached that window only.)
@MainActor
enum AppAppearance {
    static let name: NSAppearance.Name = .darkAqua

    static func apply(to app: NSApplication) {
        guard app.appearance?.name != name else { return }
        app.appearance = NSAppearance(named: name)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: ViewModel? {
        didSet {
            guard let model, model !== oldValue else { return }
            keepAwake = QueueKeepAwake(queue: model.queue)
            dockProgress = DockProgressController(queue: model.queue)
        }
    }
    weak var localizer: Localizer?
    weak var remote: RemoteHostController?
    private var keepAwake: QueueKeepAwake?
    private var dockProgress: DockProgressController?

    /// Before SwiftUI opens the first window, so the first frame is dark.
    func applicationWillFinishLaunching(_ notification: Notification) {
        AppAppearance.apply(to: NSApp)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 必须在启动完成前设好，App 没运行时点的通知才收得到。无 bundle id 的环境原因同下。
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
        }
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
                DiagnosticLog.shared.error("notification permission request failed: \(error.localizedDescription)", category: "notifications")
            } else if !granted {
                DiagnosticLog.shared.info("completion notifications are not allowed; only the in-app sound will play.", category: "notifications")
            }
        }
    }

    /// 主窗口关掉只是隐藏，任务还在继续：没有可见窗口时也不退出。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// 点 Dock 图标：把隐藏或最小化的主窗口带回来。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainWindowPresenter.shared.handleReopen(hasVisibleWindows: flag)
    }

    /// 点了完成通知：带回主窗口，并选中那个视频。条目已不在资料库时只显示窗口。
    private func openFromNotification(_ payload: CompletionNotificationPayload?) {
        MainWindowPresenter.shared.show()
        guard let payload else { return }
        AppWorkspaceCommand.pendingLibraryItemID = payload.libraryItemID
        NotificationCenter.default.post(name: AppWorkspaceCommand.showLibraryItemRequested, object: nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, let localizer, let confirmation = quitConfirmation(for: model, localizer: localizer) else {
            return .terminateNow
        }
        guard confirmAbortDownload(confirmation, localizer: localizer) else { return .terminateCancel }
        abortAllTasks(model)
        return .terminateNow
    }

    /// A normal quit cancels its tasks and cleans up, as it always has, so there is nothing
    /// to resume next time. Only a force quit, a crash or a power loss leaves job records.
    func applicationWillTerminate(_ notification: Notification) {
        model?.queue.runner.jobRecorder?.discardForGracefulQuit()
        // Tells the paired phones the Mac is going away; best effort, the
        // process ends right after.
        remote?.stop()
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    /// 主窗口就在眼前时照旧不弹横幅；窗口已隐藏或最小化时，App 虽在前台也要告诉用户。
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        await SystemQueueCompletionNotifier.resultIsOnScreen() ? [] : [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let payload = CompletionNotificationPayload(userInfo: response.notification.request.content.userInfo)
        await openFromNotification(payload)
    }
}
