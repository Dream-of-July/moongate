import AppKit
import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

enum DependencyInstallFailure: Equatable {
    case brewLaunchFailed(String)
    case installCompletedButMissing
    case uninstallCompletedButPresent
    case installIncomplete(Int32)
    case uninstallIncomplete(Int32)
}

/// 依赖组件安装：体检 → `brew install` 缺失项（流式日志）→ 完成后回到业务流程。
/// Homebrew 不存在时不静默装（curl|bash 不可接受），引导用户去 brew.sh。
@MainActor
final class DependencyInstaller: ObservableObject {
    // 初值为空：依赖体检会 spawn ffmpeg 子进程并 waitUntilExit（重入 runloop），
    // 绝不能在 @StateObject 初始化（SwiftUI 视图更新事务）里同步跑——会触发
    // AttributeGraph 重入崩溃。体检改为 refresh() 异步在后台线程执行。
    @Published var components: [DependencySetup.Component] = []
    @Published var hasChecked = false
    @Published var isRunning = false
    @Published var log = ""
    @Published var error: DependencyInstallFailure?
    /// 正在被 brew 安装/卸载的公式名集合：UI 据此让对应组件行显示旋转 loading。
    @Published var inFlightFormulas: Set<String> = []

    private var process: Process?
    /// 体检代际：每次 refresh 自增，只接受最新一次的结果，避免「卸载的慢刷新」覆盖「安装的新结果」。
    private var refreshGeneration = 0

    var brewAvailable: Bool { DependencySetup.brewPath() != nil }
    var missing: [DependencySetup.Component] { DependencySetup.missing(from: components) }
    var missingRequired: [DependencySetup.Component] { DependencySetup.missingRequired(from: components) }
    var installed: [DependencySetup.Component] { components.filter(\.isInstalled) }
    var allInstalled: Bool { missingRequired.isEmpty }
    var hasInstalled: Bool { !installed.isEmpty }
    var missingFormulaList: String { missingRequired.map(\.formula).joined(separator: ", ") }
    var installedFormulaList: String { installed.map(\.formula).joined(separator: ", ") }

    /// 异步体检：阻塞的子进程探测放到后台线程，结果回主线程发布。
    /// 用代际守卫，丢弃过期结果（卸载后立刻重装时，旧的慢刷新不能覆盖新状态）。
    func refresh() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        let checked = await Task.detached(priority: .userInitiated) {
            DependencySetup.check()
        }.value
        guard generation == refreshGeneration else { return }
        components = checked
        hasChecked = true
    }

    func install() {
        let formulas = missingRequired.map(\.formula)
        runBrew(subcommand: "install", formulas: formulas)
    }

    func uninstall(_ component: DependencySetup.Component) {
        guard component.isInstalled else { return }
        runBrew(subcommand: "uninstall", formulas: [component.formula])
    }

    private func runBrew(subcommand: String, formulas: [String]) {
        guard !isRunning, let brew = DependencySetup.brewPath() else { return }
        guard !formulas.isEmpty else { return }
        isRunning = true
        error = nil
        // 安装时点亮缺失组件行的 loading；卸载时点亮已装组件行。
        inFlightFormulas = Set(formulas)
        log = "$ brew " + subcommand + " " + formulas.joined(separator: " ") + "\n"

        let task = Process()
        task.executableURL = URL(fileURLWithPath: brew)
        task.arguments = [subcommand] + formulas
        // GUI App 的 PATH 只有系统目录，brew 自身与其子工具都需要 Homebrew 路径
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["HOMEBREW_NO_ENV_HINTS"] = "1"
        task.environment = env
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in self?.append(text) }
        }
        task.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            Task { @MainActor in self?.finish(subcommand: subcommand, status: status) }
        }
        do {
            try task.run()
            process = task
        } catch {
            isRunning = false
            self.error = .brewLaunchFailed(error.localizedDescription)
        }
    }

    func cancel() {
        process?.terminate()
    }

    private func append(_ text: String) {
        log += text
        // 防长日志膨胀：只留尾部
        if log.count > 20_000 { log = String(log.suffix(20_000)) }
    }

    private func finish(subcommand: String, status: Int32) {
        isRunning = false
        process = nil
        Task { await refreshAfterBrew(subcommand: subcommand, status: status) }
    }

    private func refreshAfterBrew(subcommand: String, status: Int32) async {
        let attemptedFormulas = inFlightFormulas
        await refresh()
        inFlightFormulas = []
        let attemptedComponents = components.filter { attemptedFormulas.contains($0.formula) }
        if subcommand == "uninstall" {
            if status != 0 {
                error = .uninstallIncomplete(status)
            } else if attemptedComponents.contains(where: { $0.isInstalled }) {
                error = .uninstallCompletedButPresent
            }
        } else {
            if status != 0 {
                error = .installIncomplete(status)
            } else if attemptedComponents.contains(where: { !$0.isInstalled }) || !allInstalled {
                error = .installCompletedButMissing
            }
        }
    }
}

/// 下载组件安装窗：列出需要的组件和状态，一个主按钮，安装时显示进度，失败时说清原因。
/// 只有用户点了安装按钮才会运行安装；打开这个窗口本身只做本机检查。
struct DependencySetupSheet: View {
    @ObservedObject var model: ViewModel
    @StateObject private var installer = DependencyInstaller()
    @EnvironmentObject private var localizer: Localizer
    @State private var showLog = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                componentSection
                if !installer.brewAvailable {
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
        .frame(width: 500)
        .animation(.smooth(duration: 0.3), value: installer.components)
        .animation(.smooth(duration: 0.3), value: installer.inFlightFormulas)
        .task { await installer.refresh() }
    }

    // MARK: - 标题

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            Text(localizer.t(L.Dependency.title))
                .font(.title3.weight(.semibold))
            Text(localizer.t(L.Dependency.description))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Spacing.xxl)
        .padding(.top, Spacing.xxl)
        .padding(.bottom, Spacing.md)
    }

    // MARK: - 组件列表

    private var componentSection: some View {
        Section {
            if installer.hasChecked {
                ForEach(installer.components) { component in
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
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(componentPurposeText(component))
                Text(component.id)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: Spacing.md)
            Text(componentStatusText(component))
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(componentAccessibilityLabel(component))
        .accessibilityValue(componentStatusText(component))
    }

    /// 安装前说清楚会发生什么：用 Homebrew 安装哪些东西。
    private var installFootnote: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(localizer.t(L.Dependency.installNotice))
                .fixedSize(horizontal: false, vertical: true)
            Text(installer.missingFormulaList)
                .textSelection(.enabled)
        }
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
            closeButton
            primaryButton
        }
        .padding(.horizontal, Spacing.xxl)
        .padding(.vertical, Spacing.lg)
    }

    private var refreshButton: some View {
        Button(localizer.t(L.Dependency.refresh)) {
            Task { await installer.refresh() }
        }
        .disabled(installer.isRunning || !installer.hasChecked)
        .help(localizer.t(L.Dependency.refreshHelp))
        .accessibilityHint(localizer.t(L.Dependency.refreshHint))
    }

    /// 安装进行中时，这个按钮会先终止安装再关闭，文案和说明都随之变化。
    private var closeButton: some View {
        Button {
            installer.cancel()
            model.closeDependencySetup()
        } label: {
            Text(installer.isRunning ? localizer.t(L.Dependency.cancelInstallAndClose) : localizer.t(L.Common.close))
        }
        .keyboardShortcut(installer.isRunning ? nil : KeyboardShortcut.cancelAction)
        .help(closeButtonHelpText)
        .accessibilityHint(closeButtonHelpText)
    }

    /// 任何时候只有一个主按钮：全部就绪 → 完成；能装 → 安装；没有 Homebrew → 去官网。
    @ViewBuilder
    private var primaryButton: some View {
        if !installer.hasChecked {
            EmptyView()
        } else if installer.allInstalled {
            Button(localizer.t(L.Dependency.done)) {
                model.completeDependencySetup()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        } else if installer.brewAvailable {
            installButton
        } else {
            openBrewButton
        }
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
        case "yt-dlp": return localizer.t(L.Dependency.purposeYtDlp)
        case "ffmpeg": return localizer.t(L.Dependency.purposeFfmpeg)
        case "deno": return localizer.t(L.Dependency.purposeDeno)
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
                .transition(.scale.combined(with: .opacity))
        } else {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
                .transition(.scale.combined(with: .opacity))
        }
    }

    private func componentStatusText(_ component: DependencySetup.Component) -> String {
        if installer.inFlightFormulas.contains(component.formula) {
            return localizer.t(L.Dependency.statusProcessing)
        }
        return component.isInstalled ? localizer.t(L.Dependency.statusInstalled) : localizer.t(L.Dependency.statusMissing)
    }

    private var closeButtonHelpText: String {
        if installer.isRunning {
            return localizer.t(L.Dependency.closeRunningHelp)
        }
        return localizer.t(L.Dependency.closeIdleHelp)
    }

    private func dependencyErrorText(_ failure: DependencyInstallFailure?) -> String? {
        switch failure {
        case .none:
            return nil
        case .brewLaunchFailed(let reason):
            return localizer.t(L.Dependency.brewLaunchFailed, reason)
        case .installCompletedButMissing:
            return localizer.t(L.Dependency.installCompletedButMissing)
        case .installIncomplete(let status):
            return localizer.t(L.Dependency.installIncomplete, Int(status))
        case .uninstallCompletedButPresent:
            return localizer.t(L.Dependency.uninstallCompletedButPresent)
        case .uninstallIncomplete(let status):
            return localizer.t(L.Dependency.uninstallIncomplete, Int(status))
        }
    }
}
