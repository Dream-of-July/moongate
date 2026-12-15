import AppKit
import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

enum DependencyInstallFailure: Equatable {
    case brewLaunchFailed(String)
    case installCompletedButMissing
    case installIncomplete(Int32)
}

/// 本机体检的一次结果：组件状态 + 有没有 Homebrew。
private struct DependencySnapshot: Sendable {
    let components: [DependencySetup.Component]
    let brewAvailable: Bool
}

/// Homebrew 只管 ffmpeg：yt-dlp 和 deno 由 App 自己准备和更新（`ComponentService`），
/// 这里绝不会对它们运行 brew install / upgrade。
/// 体检 → 用户点了安装才 `brew install` 缺的 ffmpeg（流式日志）→ 完成后回到业务流程。
/// Homebrew 不存在时不静默装（curl|bash 不可接受），引导用户去 brew.sh。
@MainActor
final class DependencyInstaller: ObservableObject {
    /// Components the app prepares itself; never installed or upgraded with Homebrew.
    static let appManagedComponentIDs: Set<String> = Set(ManagedComponentID.allCases.map(\.rawValue))

    // 初值为空：依赖体检会 spawn ffmpeg 子进程并 waitUntilExit（重入 runloop），
    // 绝不能在 @StateObject 初始化（SwiftUI 视图更新事务）里同步跑——会触发
    // AttributeGraph 重入崩溃。体检改为 refresh() 异步在后台线程执行。
    @Published var components: [DependencySetup.Component] = []
    @Published var hasChecked = false
    @Published var isRunning = false
    @Published var log = ""
    @Published var error: DependencyInstallFailure?
    /// 正在被 brew 安装的公式名集合：UI 据此让对应组件行显示旋转 loading。
    @Published var inFlightFormulas: Set<String> = []
    @Published private(set) var brewAvailable = DependencySetup.brewPath() != nil

    private let runner: any ProcessRunning
    private var installTask: Task<Void, Never>?
    /// 体检代际：每次 refresh 自增，只接受最新一次的结果。
    private var refreshGeneration = 0

    init(runner: any ProcessRunning = ProcessRunner()) {
        self.runner = runner
    }

    /// Components that come from Homebrew (ffmpeg).
    var homebrewComponents: [DependencySetup.Component] {
        components.filter { !Self.appManagedComponentIDs.contains($0.id) }
    }
    var missingRequired: [DependencySetup.Component] {
        DependencySetup.missingRequired(from: homebrewComponents)
    }
    var allInstalled: Bool { missingRequired.isEmpty }
    var missingFormulaList: String { missingRequired.map(\.formula).joined(separator: ", ") }

    /// 异步体检：阻塞的子进程探测放到后台线程，结果回主线程发布。
    func refresh() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        let snapshot: DependencySnapshot = await Task.detached(priority: .userInitiated) { () -> DependencySnapshot in
            DependencySnapshot(
                components: DependencySetup.check(),
                brewAvailable: DependencySetup.brewPath() != nil
            )
        }.value
        guard generation == refreshGeneration else { return }
        components = snapshot.components
        brewAvailable = snapshot.brewAvailable
        hasChecked = true
    }

    /// 只由「安装缺少的组件」按钮调用：只装 Homebrew 管的组件（ffmpeg）。
    func install() {
        let formulas = missingRequired.map(\.formula)
        guard !isRunning, let brew = DependencySetup.brewPath(), !formulas.isEmpty else { return }
        isRunning = true
        error = nil
        inFlightFormulas = Set(formulas)
        log = "$ brew install " + formulas.joined(separator: " ") + "\n"

        let spec = Self.installSpec(brew: brew, formulas: formulas)
        let runner = self.runner
        installTask = Task { [weak self] in
            do {
                let outcome = try await runner.run(spec, options: Self.installOptions) { _, line in
                    Task { @MainActor in self?.append(line + "\n") }
                }
                self?.finish(status: outcome.status)
            } catch {
                self?.failToLaunch(error)
            }
        }
    }

    /// `brew install <formulas>`, with the PATH Homebrew and its helpers need.
    nonisolated static func installSpec(
        brew: String,
        formulas: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ProcessSpec {
        // GUI App 的 PATH 只有系统目录，brew 自身与其子工具都需要 Homebrew 路径
        var env = environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        return ProcessSpec(
            executable: URL(fileURLWithPath: brew),
            arguments: ["install"] + formulas,
            environment: env
        )
    }

    /// Both streams go to the log line by line. An install has no fixed length, so there is
    /// no absolute limit; a brew that prints nothing for half an hour is hung and is stopped.
    /// Cancelling asks brew to stop (SIGTERM) and kills what is left a few seconds later.
    nonisolated static var installOptions: ProcessRunOptions {
        ProcessRunOptions(
            lineStreams: [.stdout, .stderr],
            stallTimeout: 30 * 60,
            stopPolicy: .terminateThenKill(grace: 5, scope: .tree)
        )
    }

    func cancel() {
        installTask?.cancel()
    }

    private func failToLaunch(_ error: any Error) {
        installTask = nil
        isRunning = false
        inFlightFormulas = []
        let reason = (error as? ProcessLaunchError)?.underlying ?? error.localizedDescription
        self.error = .brewLaunchFailed(reason)
    }

    private func append(_ text: String) {
        log += text
        // 防长日志膨胀：只留尾部
        if log.count > 20_000 { log = String(log.suffix(20_000)) }
    }

    private func finish(status: Int32) {
        installTask = nil
        // isRunning 保持到复查结束：期间「重新检测」不可用，免得新一轮体检让这次复查被丢弃、结果判错。
        Task { await refreshAfterInstall(status: status) }
    }

    private func refreshAfterInstall(status: Int32) async {
        let attemptedFormulas = inFlightFormulas
        await refresh()
        isRunning = false
        inFlightFormulas = []
        let attempted = components.filter { attemptedFormulas.contains($0.formula) }
        if status != 0 {
            DiagnosticLog.shared.error("homebrew install exited with status \(status)", category: "components")
            error = .installIncomplete(status)
        } else if attempted.contains(where: { !$0.isInstalled }) || !allInstalled {
            error = .installCompletedButMissing
        }
    }
}

/// 下载组件窗：只列 Homebrew 的组件（ffmpeg），缺的时候一个主按钮安装（没有 Homebrew → 去官网）。
/// yt-dlp 和 deno 由月之门自己更新，它们的版本和「回到上一版」在设置 › 存储与组件 › 详细信息。
/// 打开这个窗口本身只做本机检查，不联网、不安装。
/// 从设置打开时它是设置窗口的 sheet，`onClose` 由设置给；从主窗口打开时为 nil，走主窗口的收起。
struct DependencySetupSheet: View {
    @ObservedObject var model: ViewModel
    var onClose: (() -> Void)? = nil
    @StateObject private var installer = DependencyInstaller()
    @EnvironmentObject private var localizer: Localizer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showLog = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                componentSection
                if showsNoBrewSection {
                    noBrewSection
                }
                if showsActivity {
                    activitySection
                }
            }
            .formStyle(.grouped)
            .frame(minHeight: 260)
            Divider()
            actionBar
        }
        .frame(width: 520)
        // Reduce Motion: rows change in place instead of animating.
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: installer.components)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: installer.inFlightFormulas)
        .task {
            async let statuses: Void = model.components.refreshStatuses()
            await installer.refresh()
            await statuses
        }
    }

    /// 只有缺 ffmpeg 而且没有 Homebrew 时才提 Homebrew 安装。
    private var showsNoBrewSection: Bool {
        !installer.brewAvailable && installer.hasChecked && !installer.allInstalled
    }

    // MARK: - 标题

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text(localizer.t(headerTitleKey))
                .font(.headline)
            // 只在为压字幕打开时多说一句：别的时候标题已经够了。
            if model.dependencySetupIsForBurning {
                Text(localizer.t(L.Components.sheetBurnDescription))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Spacing.xxl)
        .padding(.top, Spacing.xxl)
        .padding(.bottom, Spacing.md)
    }

    /// 缺 ffmpeg 时是「安装下载组件」，组件都在时只是「下载组件」。
    private var headerTitleKey: String {
        installer.hasChecked && !installer.allInstalled ? L.Dependency.title : L.Components.sectionTitle
    }

    // MARK: - 组件列表

    private var componentSection: some View {
        Section {
            if installer.hasChecked {
                ForEach(installer.homebrewComponents) { component in
                    componentRow(component)
                }
            } else {
                checkingRow
            }
        } footer: {
            if installer.hasChecked, installer.brewAvailable, !installer.allInstalled {
                installFootnote
            }
        }
    }

    private var checkingRow: some View {
        HStack(spacing: Spacing.md) {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(localizer.t(L.Dependency.checkingAccessibility))
            Text(localizer.t(L.Dependency.checking))
                .foregroundStyle(.secondary)
        }
    }

    private func componentRow(_ component: DependencySetup.Component) -> some View {
        HStack(spacing: Spacing.lg) {
            componentStatusIcon(component)
                .frame(width: 20, height: 20)
            // 工具名只放在悬停提示里，正文只说它做什么。
            Text(componentPurposeText(component))
                .help(component.id)
            Spacer(minLength: Spacing.md)
            Text(componentStatusText(component))
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(componentAccessibilityLabel(component))
        .accessibilityValue(componentStatusText(component))
    }

    /// 安装前说清楚会发生什么，一行：会用 Homebrew 安装：ffmpeg-full。
    private var installFootnote: some View {
        Text(localizer.t(L.Dependency.installNoticeLine, installer.missingFormulaList))
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    // MARK: - 没有 Homebrew

    private var noBrewSection: some View {
        Section {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(localizer.t(L.Dependency.noBrewTitle))
                Text(localizer.t(L.Dependency.noBrewDescription))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 进度与结果

    private var showsActivity: Bool {
        installer.isRunning || installer.error != nil || !installer.log.isEmpty
    }

    private var activitySection: some View {
        Section {
            if installer.isRunning {
                installProgress
            }
            if let errorText = dependencyErrorText(installer.error) {
                Label {
                    Text(errorText)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
            if !installer.log.isEmpty {
                DisclosureGroup(localizer.t(L.Dependency.showLog), isExpanded: $showLog) {
                    installLog
                }
            }
        }
    }

    private var installProgress: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text(localizer.t(L.Dependency.installing))
            ProgressView()
                .progressViewStyle(.linear)
                .accessibilityLabel(localizer.t(L.Dependency.installingMissingAccessibility))
        }
    }

    private var installLog: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(installer.log)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id("tail")
            }
            .frame(height: 140)
            .accessibilityLabel(localizer.t(L.Dependency.logAccessibility))
            .onChange(of: installer.log) {
                proxy.scrollTo("tail", anchor: .bottom)
            }
        }
    }

    // MARK: - 操作

    private var actionBar: some View {
        HStack(spacing: Spacing.md) {
            refreshButton
            Spacer(minLength: 0)
            if installer.isRunning {
                closeButton
            } else if showsCancel {
                cancelButton
            }
            primaryButton
        }
        .padding(.horizontal, Spacing.xxl)
        .padding(.vertical, Spacing.lg)
    }

    private var refreshButton: some View {
        Button(localizer.t(L.Dependency.refresh)) {
            Task {
                async let statuses: Void = model.components.refreshStatuses()
                await installer.refresh()
                await statuses
            }
        }
        .disabled(installer.isRunning || !installer.hasChecked)
        .help(localizer.t(L.Dependency.refreshHelp))
        .accessibilityHint(localizer.t(L.Dependency.refreshHint))
    }

    /// 只在 Homebrew 安装进行中出现：先终止安装再关闭。平时「完成」就是关闭，不再重复一个按钮。
    private var closeButton: some View {
        Button {
            installer.cancel()
            close()
        } label: {
            Text(localizer.t(L.Dependency.cancelInstallAndClose))
        }
        .keyboardShortcut(.cancelAction)
        .help(localizer.t(L.Dependency.closeRunningHelp))
        .accessibilityHint(localizer.t(L.Dependency.closeRunningHelp))
    }

    /// 有组件缺着、又没在安装时，主按钮是「安装」或「打开 brew.sh」，不是「完成」：
    /// 没有这个按钮就关不掉窗口（Esc 也不行）。全部就绪时「完成」就是关闭，不再多一个。
    private var showsCancel: Bool {
        installer.hasChecked && !installer.allInstalled
    }

    private var cancelButton: some View {
        Button(localizer.t(L.Common.cancel)) {
            close()
        }
        .keyboardShortcut(.cancelAction)
    }

    /// 取消或关掉：设置里的 sheet 交给设置收起；主窗口的走它自己的收起。
    private func close() {
        if let onClose {
            model.dependencySetupIsForBurning = false
            onClose()
        } else {
            model.closeDependencySetup()
        }
    }

    /// 任何时候只有一个主按钮：缺 ffmpeg → 安装（没有 Homebrew → 去官网）；其余 → 完成。
    @ViewBuilder
    private var primaryButton: some View {
        if !installer.hasChecked || installer.allInstalled {
            doneButton
        } else if installer.brewAvailable {
            installButton
        } else {
            openBrewButton
        }
    }

    private var doneButton: some View {
        Button(localizer.t(L.Dependency.done)) {
            if let onClose {
                model.dependencySetupIsForBurning = false
                onClose()
            } else {
                model.completeDependencySetup()
            }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
        .disabled(installer.isRunning)
    }

    private var installButton: some View {
        Button(localizer.t(L.Dependency.installMissing)) {
            installer.install()
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
        .disabled(installer.isRunning)
        .help(localizer.t(L.Dependency.installHelp))
        .accessibilityHint(localizer.t(L.Dependency.installHint))
    }

    private var openBrewButton: some View {
        Button(localizer.t(L.Dependency.openBrew)) {
            if let url = URL(string: brewHomepage) {
                NSWorkspace.shared.open(url)
            }
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
        .help(localizer.t(L.Dependency.openBrewHelp))
        .accessibilityHint(localizer.t(L.Dependency.openBrewHint))
    }

    /// Homebrew 官网按界面语言打开对应的页面。
    private var brewHomepage: String {
        switch localizer.resolved {
        case .zhHans: return "https://brew.sh/zh-cn/"
        case .zhHant: return "https://brew.sh/zh-tw/"
        case .en: return "https://brew.sh/"
        }
    }

    private func componentAccessibilityLabel(_ component: DependencySetup.Component) -> String {
        localizer.t(L.Dependency.componentAccessibilityLabel, component.id, componentPurposeText(component))
    }

    private func componentPurposeText(_ component: DependencySetup.Component) -> String {
        switch component.id {
        case "ffmpeg": return localizer.t(L.Dependency.purposeFfmpeg)
        default: return component.purpose
        }
    }

    /// 组件行状态图标：进行中=旋转 loading；已装=绿勾；待装=橙色感叹号。
    @ViewBuilder
    private func componentStatusIcon(_ component: DependencySetup.Component) -> some View {
        if installer.inFlightFormulas.contains(component.formula) {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(localizer.t(L.Dependency.processingAccessibility))
        } else if component.isInstalled {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .transition(reduceMotion ? AnyTransition.identity : AnyTransition.scale.combined(with: .opacity))
        } else {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
                .transition(reduceMotion ? AnyTransition.identity : AnyTransition.scale.combined(with: .opacity))
        }
    }

    private func componentStatusText(_ component: DependencySetup.Component) -> String {
        if installer.inFlightFormulas.contains(component.formula) {
            return localizer.t(L.Dependency.statusProcessing)
        }
        return component.isInstalled ? localizer.t(L.Dependency.statusInstalled) : localizer.t(L.Dependency.statusMissing)
    }

    private func dependencyErrorText(_ failure: DependencyInstallFailure?) -> String? {
        switch failure {
        case .none:
            return nil
        case .brewLaunchFailed(let reason):
            return localizer.t(L.Dependency.brewLaunchFailed, reason)
        case .installCompletedButMissing:
            return localizer.t(L.Dependency.installCompletedButMissing)
        case .installIncomplete:
            // The exit status is in the log below and in the diagnostics.
            return localizer.t(L.Dependency.installIncomplete)
        }
    }
}
