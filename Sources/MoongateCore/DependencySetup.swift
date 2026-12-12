import Foundation

#if !os(Windows)
/// macOS 依赖体检与一键安装支持：缺 yt-dlp/ffmpeg/deno 时 GUI 弹引导，
/// 经 Homebrew 安装；Homebrew 不存在时引导用户先装（绝不静默 curl|bash）。
public enum DependencySetup {

    public struct Component: Identifiable, Equatable {
        /// 展示名 = 二进制名
        public let id: String
        /// brew 公式名
        public let formula: String
        /// 一句话用途
        public let purpose: String
        public let isInstalled: Bool
        /// 是否属于普通下载链路的必需组件。
        public let isRequired: Bool
        /// 检测到的可执行文件路径；nil 表示未安装或不是本机可探测路径。
        public let installPath: String?

        public init(
            id: String,
            formula: String,
            purpose: String,
            isInstalled: Bool,
            isRequired: Bool,
            installPath: String? = nil
        ) {
            self.id = id
            self.formula = formula
            self.purpose = purpose
            self.isInstalled = isInstalled
            self.isRequired = isRequired
            self.installPath = installPath
        }
    }

    /// 依赖体检。ffmpeg 与 Burner 同口径：必须带 subtitles/libass 渲染能力；
    /// JS 运行时只认 deno：yt-dlp 解 YouTube n-challenge 默认只启用它，只装了 node 仍会报「没有可用的运行时」。
    public static func check() -> [Component] {
        check(locate: find)
    }

    /// deno 是否已装在本机。失败映射用它区分「没装运行时」和「装了但 yt-dlp 不认（版本过旧）」。
    public static func isScriptRuntimeInstalled() -> Bool {
        find("deno") != nil
    }

    internal static func check(locate: (String) -> String?) -> [Component] {
        let ytDlpPath = locate("yt-dlp")
        let subtitleRendererFfmpegPath = FFmpegBurner.locateSubtitleRendererFFmpeg()
        let jsRuntimePath = locate("deno")
        return components(
            ytDlpInstalled: ytDlpPath != nil,
            subtitleRendererFfmpegInstalled: subtitleRendererFfmpegPath != nil,
            jsRuntimeInstalled: jsRuntimePath != nil,
            ytDlpPath: ytDlpPath,
            subtitleRendererFfmpegPath: subtitleRendererFfmpegPath,
            jsRuntimePath: jsRuntimePath
        )
    }

    internal static func components(
        ytDlpInstalled: Bool,
        subtitleRendererFfmpegInstalled: Bool,
        jsRuntimeInstalled: Bool,
        ytDlpPath: String? = nil,
        subtitleRendererFfmpegPath: String? = nil,
        jsRuntimePath: String? = nil
    ) -> [Component] {
        [
            Component(
                id: "yt-dlp", formula: "yt-dlp",
                purpose: CoreL10n.t(L.Dependency.purposeYtDlp),
                isInstalled: ytDlpInstalled,
                isRequired: true,
                installPath: ytDlpPath
            ),
            Component(
                id: "ffmpeg", formula: "ffmpeg-full",
                purpose: CoreL10n.t(L.Dependency.purposeFfmpeg),
                isInstalled: subtitleRendererFfmpegInstalled,
                isRequired: true,
                installPath: subtitleRendererFfmpegPath
            ),
            Component(
                id: "deno", formula: "deno",
                purpose: CoreL10n.t(L.Dependency.purposeDeno),
                isInstalled: jsRuntimeInstalled,
                isRequired: true,
                installPath: jsRuntimePath
            ),
        ]
    }

    public static func missing(from components: [Component]) -> [Component] {
        components.filter { !$0.isInstalled }
    }

    public static func missingRequired(from components: [Component]) -> [Component] {
        components.filter { $0.isRequired && !$0.isInstalled }
    }

    public static func missingOptional(from components: [Component]) -> [Component] {
        components.filter { !$0.isRequired && !$0.isInstalled }
    }

    public static func needsSetup(_ components: [Component]) -> Bool {
        !missingRequired(from: components).isEmpty
    }

    public static var missing: [Component] { missingRequired(from: check()) }

    /// Homebrew 可执行路径（Apple Silicon / Intel 双位置）。
    public static func brewPath() -> String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Same search order as the download engine (`ComponentLocator`): app-managed -> env var ->
    /// Homebrew -> /usr/bin -> PATH, so the check and the engine never disagree.
    private static func find(_ name: String) -> String? {
        find(name, locator: .standard)
    }

    internal static func find(_ name: String, locator: ComponentLocator) -> String? {
        locator.locate(.named(name))?.path
    }

    // MARK: - 更新（只在用户点击「更新组件」后运行）

    /// 网站改版后解析失败，通常更新这两个组件就能恢复：下载器本身和它解网页脚本用的运行环境。
    /// 视频处理组件（ffmpeg）与解析无关，体积又大，不在这里顺带升级。
    public static let linkAnalysisComponentIDs: [String] = ["yt-dlp", "deno"]

    /// Homebrew 里的一个具体安装版本（Cellar/<formula>/<version>）。
    public struct HomebrewKeg: Equatable, Sendable {
        public let formula: String
        public let version: String

        public init(formula: String, version: String) {
            self.formula = formula
            self.version = version
        }
    }

    /// 「更新组件」会做什么：用 Homebrew 升级哪些公式；哪些组件不归 Homebrew 管、只能由用户自己更新。
    public struct UpdatePlan: Equatable, Sendable {
        /// `brew upgrade` 的参数，按组件顺序、去重。
        public let formulas: [String]
        /// 已安装但不是 Homebrew 装的组件 id（如自己下载的独立版 yt-dlp）。
        public let unmanagedComponentIDs: [String]

        public init(formulas: [String], unmanagedComponentIDs: [String]) {
            self.formulas = formulas
            self.unmanagedComponentIDs = unmanagedComponentIDs
        }

        public static let empty = UpdatePlan(formulas: [], unmanagedComponentIDs: [])

        public var canUpdate: Bool { !formulas.isEmpty }
    }

    /// 一次 `brew upgrade` 的结果。
    public enum UpdateOutcome: Equatable, Sendable {
        /// 至少一个组件换成了新版本。
        case updated
        /// 命令正常结束，但没有任何组件变化（已经是最新）。
        case alreadyCurrent
        /// 命令失败，附退出码。
        case failed(Int32)
    }

    /// 从解析过符号链接的真实路径里认出 Homebrew 安装：`…/Cellar/<formula>/<version>/…`。
    /// 不在 Cellar 里的（独立二进制、pip、系统自带）返回 nil。
    public static func homebrewKeg(inResolvedPath path: String) -> HomebrewKeg? {
        let parts = path.split(separator: "/").map(String.init)
        guard let cellarIndex = parts.lastIndex(of: "Cellar"),
              cellarIndex + 2 < parts.count else {
            return nil
        }
        let formula = parts[cellarIndex + 1]
        let version = parts[cellarIndex + 2]
        guard !formula.isEmpty, !version.isEmpty else { return nil }
        return HomebrewKeg(formula: formula, version: version)
    }

    /// 已安装组件各自对应的 Homebrew 安装（按组件 id）。`resolve` 把可执行文件路径解析到真实位置。
    public static func homebrewKegs(
        for components: [Component],
        resolve: (String) -> String = { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
    ) -> [String: HomebrewKeg] {
        var kegs: [String: HomebrewKeg] = [:]
        for component in components where component.isInstalled {
            guard let path = component.installPath,
                  let keg = homebrewKeg(inResolvedPath: resolve(path)) else { continue }
            kegs[component.id] = keg
        }
        return kegs
    }

    /// 只看与链接解析有关、已经装好的组件：归 Homebrew 管的进 `formulas`，其余进 `unmanagedComponentIDs`。
    /// 没有 Homebrew 时一律当作需要用户自己更新。
    public static func updatePlan(
        for components: [Component],
        kegs: [String: HomebrewKeg],
        brewAvailable: Bool
    ) -> UpdatePlan {
        var formulas: [String] = []
        var unmanaged: [String] = []
        for component in components
        where component.isInstalled && linkAnalysisComponentIDs.contains(component.id) {
            if brewAvailable, let keg = kegs[component.id] {
                if !formulas.contains(keg.formula) { formulas.append(keg.formula) }
            } else {
                unmanaged.append(component.id)
            }
        }
        return UpdatePlan(formulas: formulas, unmanagedComponentIDs: unmanaged)
    }

    /// 判断一次 `brew upgrade` 是否真的换了版本。比较升级前后各公式的安装版本；
    /// 版本没变时，退出码 0 或日志说明「已经安装」都算「已是最新」。
    public static func updateOutcome(
        status: Int32,
        formulas: [String],
        kegsBefore: [String: HomebrewKeg],
        kegsAfter: [String: HomebrewKeg],
        log: String
    ) -> UpdateOutcome {
        let targeted = Set(formulas)
        func versions(_ kegs: [String: HomebrewKeg]) -> [String: String] {
            var result: [String: String] = [:]
            for keg in kegs.values where targeted.contains(keg.formula) {
                result[keg.formula] = keg.version
            }
            return result
        }
        let before = versions(kegsBefore)
        let after = versions(kegsAfter)
        let changed = targeted.contains { formula in
            guard let old = before[formula], let current = after[formula] else { return false }
            return old != current
        }
        if changed { return .updated }
        if status == 0 { return .alreadyCurrent }
        let lower = log.lowercased()
        let reportsCurrent = lower.contains("already installed") || lower.contains("already up-to-date")
        let reportsError = lower.components(separatedBy: .newlines).contains { line in
            line.trimmingCharacters(in: .whitespaces).hasPrefix("error:")
        }
        if reportsCurrent && !reportsError { return .alreadyCurrent }
        return .failed(status)
    }

    /// 组件窗关闭后，留着的链接要不要自动重试。
    /// 缺组件：装齐了就重试。组件过旧：只有这次真的更新成功才重试，否则原样放回、不自动重试。
    public static func componentRecoverySucceeded(
        needsUpdate: Bool,
        updateSucceeded: Bool,
        requiredComponentsPresent: @autoclosure () -> Bool
    ) -> Bool {
        if needsUpdate && !updateSucceeded { return false }
        return requiredComponentsPresent()
    }

}

extension DependencySetup.Component: Sendable {}
#endif
