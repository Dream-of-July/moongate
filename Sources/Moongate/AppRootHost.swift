import Foundation
import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

/// App 菜单与资料库工作台之间的轻量命令桥。
///
/// 命令不依赖某个具体列或视图实例：根视图监听新建下载与粘贴链接，资料库监听查找与全部开始。
enum AppWorkspaceCommand {
    static let newDownloadRequested = Notification.Name("com.moongate.workspace.newDownloadRequested")
    static let startAllRequested = Notification.Name("com.moongate.workspace.startAllRequested")
    static let searchRequested = Notification.Name("com.moongate.workspace.searchRequested")
    /// ⇧⌘V：把剪贴板里的链接带进「新建下载」。
    static let pasteLinksRequested = Notification.Name("com.moongate.workspace.pasteLinksRequested")
    /// ⌘N / ⇧⌘V 发出时主窗口可能还没建好、收不到通知；先记下请求，
    /// 主窗口出现时（ContentView.onAppear）补上。收到通知或补上后清掉。
    @MainActor static var pendingNewDownloadRequest = false
    /// 点了完成通知：在资料库里选中 `pendingLibraryItemID`。
    static let showLibraryItemRequested = Notification.Name("com.moongate.workspace.showLibraryItemRequested")
    /// 通知可能是在 App 没运行时点的；资料库读完后再选中。
    @MainActor static var pendingLibraryItemID: UUID?
}

/// 根级「新建下载」sheet：粘贴链接，选好字幕，点「下载」就开始。
///
/// 默认路径只有链接和「字幕」一个选择；画质、格式、语言和样式都取自设置，
/// 收在「更多选项」里。没能开始的链接留在输入框，并附上原因和对应的修复按钮。
struct RootNewDownloadSheet: View {
    @ObservedObject var model: ViewModel
    @EnvironmentObject private var localizer: Localizer
    @Environment(\.dismiss) private var dismiss
    @State private var urlText: String
    @State private var draft: DownloadOptionsDraft
    @State private var issues: [NewDownloadIssue]
    @State private var retriesOnAppear: Bool
    @State private var moreOptionsExpanded = false
    @State private var isSubmitting = false
    @State private var startedCount = 0
    @State private var submitTask: Task<Void, Never>?
    @FocusState private var urlFieldFocused: Bool

    init(model: ViewModel) {
        self.model = model
        // 从登录或组件安装回来时，链接、选项和失败原因原样恢复。
        let carryover = model.newDownloadCarryover
        self._urlText = State(initialValue: carryover?.text ?? "")
        self._draft = State(initialValue: carryover?.draft ?? .defaults(from: model.settings))
        self._issues = State(initialValue: carryover?.issues ?? [])
        self._retriesOnAppear = State(initialValue: carryover?.retriesAutomatically ?? false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xl) {
            Text(localizer.t(L.App.newDownloadCommand))
                .font(.headline)
            linkSection
            optionsSection
            if !issues.isEmpty {
                issueSection
            }
            footer
        }
        .padding(Spacing.xxl)
        .frame(width: 500)
        .interactiveDismissDisabled(isSubmitting)
        .onAppear { prepare() }
        .onReceive(NotificationCenter.default.publisher(for: AppWorkspaceCommand.pasteLinksRequested)) { _ in
            // 已经打开时再按 ⇧⌘V：把剪贴板里的链接追加进来。
            if let links = model.clipboardLinksForNewDownload() {
                _ = appendLinks(from: links)
            }
        }
        .onDisappear {
            if isSubmitting { model.cancelParse() }
            submitTask?.cancel()
        }
    }

    // MARK: - 链接

    private var linkSection: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            TextField(
                localizer.t(L.Download.linkPlaceholder),
                text: $urlText,
                axis: .vertical
            )
            .textFieldStyle(.roundedBorder)
            .lineLimit(3...6)
            .focused($urlFieldFocused)
            .disabled(isSubmitting)
            .onSubmit { submit() }
            .accessibilityLabel(localizer.t(L.Main.urlInputAccessibility))
            .dropDestination(for: String.self) { items, _ in
                appendLinks(from: items.joined(separator: "\n"))
            }

            Text(linkCountText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var linkCount: Int {
        ViewModel.extractURLs(from: urlText).count
    }

    private var linkCountText: String {
        let count = linkCount
        return count == 0
            ? localizer.t(L.Download.multipleLinksHint)
            : localizer.t(L.Download.linkCount, count)
    }

    // MARK: - 选项

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            optionRow(localizer.t(L.Download.subtitleResult)) {
                Picker(localizer.t(L.Download.subtitleResult), selection: $draft.subtitleOutcome) {
                    ForEach(DownloadSubtitleOutcome.allCases) { outcome in
                        Text(localizer.t(outcome.localizationKey)).tag(outcome)
                    }
                }
            }

            Text(subtitleOutcomeHint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            DisclosureGroup(localizer.t(L.Download.moreOptions), isExpanded: $moreOptionsExpanded) {
                moreOptions
                    .padding(.top, Spacing.md)
            }
        }
        .disabled(isSubmitting)
    }

    private var moreOptions: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            optionRow(localizer.t(L.Download.quality)) {
                Picker(localizer.t(L.Download.quality), selection: qualityBinding) {
                    ForEach(NewDownloadQuality.allCases) { quality in
                        Text(localizer.t(quality.localizationKey)).tag(quality)
                    }
                }
            }

            optionRow(localizer.t(L.Download.outputFormat)) {
                Picker(localizer.t(L.Download.outputFormat), selection: outputFormatBinding) {
                    Text(localizer.t(L.Download.outputOriginal)).tag(OutputFormat.original.rawValue)
                    Text(localizer.t(L.Download.outputMP4H264)).tag(OutputFormat.mp4H264.rawValue)
                    Text(localizer.t(L.Download.outputMP4H265)).tag(OutputFormat.mp4H265.rawValue)
                    Text(localizer.t(L.Download.outputMKV)).tag(OutputFormat.mkv.rawValue)
                }
            }

            if draft.showsTranslationOptions {
                optionRow(localizer.t(L.Download.targetLanguage)) {
                    Picker(localizer.t(L.Download.targetLanguage), selection: $draft.targetLanguage) {
                        Text(localizer.t(L.Download.languageChineseSimplified)).tag("zh-Hans")
                        Text(localizer.t(L.Download.languageChineseTraditional)).tag("zh-Hant")
                        Text(localizer.t(L.Download.languageEnglish)).tag("en")
                        if !Self.listedTargetLanguages.contains(draft.targetLanguage) {
                            Text(draft.targetLanguage).tag(draft.targetLanguage)
                        }
                    }
                }

                if draft.subtitleOutcome == .embeddedTranslation {
                    optionRow(localizer.t(L.Download.subtitleStyle)) {
                        Picker(localizer.t(L.Download.subtitleStyle), selection: subtitleStyleBinding) {
                            Text(localizer.t(L.Download.subtitleStyleBilingual)).tag(SubtitleStyle.bilingual.rawValue)
                            Text(localizer.t(L.Download.subtitleStyleTranslationOnly)).tag(SubtitleStyle.chineseOnly.rawValue)
                        }
                    }
                }
            }
        }
    }

    /// 标题在左、控件在右的一行。控件自带的标题只留给辅助功能。
    private func optionRow<Control: View>(
        _ title: String,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(spacing: Spacing.md) {
            Text(title)
            Spacer(minLength: Spacing.md)
            control()
                .labelsHidden()
                .fixedSize()
        }
    }

    private static let listedTargetLanguages: [String] = ["zh-Hans", "zh-Hant", "en"]

    private var targetLanguageName: String {
        switch draft.targetLanguage {
        case "zh-Hans": return localizer.t(L.Download.languageChineseSimplified)
        case "zh-Hant": return localizer.t(L.Download.languageChineseTraditional)
        case "en": return localizer.t(L.Download.languageEnglish)
        default: return draft.targetLanguage
        }
    }

    private var subtitleOutcomeHint: String {
        switch draft.subtitleOutcome {
        case .none:
            return localizer.t(L.Download.subtitleHintNone)
        case .original:
            return localizer.t(L.Download.subtitleHintOriginal)
        case .translatedFile:
            return localizer.t(L.Download.subtitleHintTranslated, targetLanguageName)
        case .embeddedTranslation:
            return localizer.t(L.Download.subtitleHintEmbedded, targetLanguageName)
        }
    }

    private var qualityBinding: Binding<NewDownloadQuality> {
        Binding(
            get: { NewDownloadQuality(selector: draft.quality) },
            set: { draft.quality = $0.selector }
        )
    }

    private var outputFormatBinding: Binding<String> {
        Binding(
            get: { draft.outputFormat.rawValue },
            set: { draft.outputFormat = OutputFormat(rawValue: $0) ?? .original }
        )
    }

    private var subtitleStyleBinding: Binding<String> {
        Binding(
            get: { draft.subtitleStyle.rawValue },
            set: { draft.subtitleStyle = SubtitleStyle(rawValue: $0) ?? .bilingual }
        )
    }

    // MARK: - 没能开始的链接

    @ViewBuilder
    private var issueSection: some View {
        if issues.count > 4 {
            ScrollView {
                issueRows
            }
            .frame(height: 220)
        } else {
            issueRows
        }
    }

    private var issueRows: some View {
        VStack(alignment: .leading, spacing: Spacing.lg) {
            ForEach(issues) { issue in
                NewDownloadIssueRow(
                    issue: issue,
                    actionTitle: actionTitle(for: issue.recovery),
                    isBusy: isSubmitting,
                    action: { perform(issue) }
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func actionTitle(for recovery: NewDownloadIssue.Recovery) -> String? {
        switch recovery {
        case .login:
            return localizer.t(L.Download.actionLogin)
        case .components:
            return localizer.t(L.Download.actionCheckComponents)
        case .retry:
            return localizer.t(L.Common.retry)
        case .translationSettings:
            return localizer.t(L.Download.actionTranslationSettings)
        case .localRecognition, .cloudRecognition:
            return localizer.t(L.Download.actionOpenSettings)
        case .none:
            return nil
        }
    }

    private func perform(_ issue: NewDownloadIssue) {
        switch issue.recovery {
        case .login, .components:
            // 同一个窗口一次只能有一张 sheet：先交出链接和选项，再让位给修复流程。
            model.beginNewDownloadRecovery(
                issue.recovery,
                carryover: NewDownloadCarryover(text: urlText, draft: draft, issues: issues)
            )
            dismiss()
        case .retry:
            submit()
        case .translationSettings:
            model.openSettings(paneID: "aiServices")
            dismissIfNothingIsLeft()
        case .localRecognition(let queueID):
            model.openLocalASRSettings(forQueuedTaskID: queueID)
            dismissIfNothingIsLeft()
        case .cloudRecognition(let queueID):
            model.openCloudASRSettings(forQueuedTaskID: queueID)
            dismissIfNothingIsLeft()
        case .none:
            break
        }
    }

    private func dismissIfNothingIsLeft() {
        if linkCount == 0 { dismiss() }
    }

    // MARK: - 操作

    private var footer: some View {
        HStack(spacing: Spacing.md) {
            if isSubmitting {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(progressText)
            } else if startedCount > 0 {
                Text(localizer.t(L.Main.batchAdded, startedCount))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            if isFinished {
                Button(localizer.t(L.Common.done)) { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                Button(localizer.t(L.Common.cancel)) { cancel() }
                    .keyboardShortcut(.cancelAction)

                Button(isSubmitting ? progressText : localizer.t(L.Download.download)) { submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSubmitting || linkCount == 0)
            }
        }
    }

    /// 输入框里已经没有待处理的链接，只剩需要看一眼的结果。
    private var isFinished: Bool {
        !isSubmitting && linkCount == 0 && (startedCount > 0 || !issues.isEmpty)
    }

    private var progressText: String {
        if let progress = model.newDownloadProgress {
            return localizer.t(L.Download.resolvingProgress, progress.current, progress.total)
        }
        return localizer.t(L.Download.resolvingLinks)
    }

    private func prepare() {
        let restored = model.newDownloadCarryover != nil
        if restored {
            model.consumeNewDownloadCarryover()
        } else if urlText.isEmpty, let links = model.clipboardLinksForNewDownload() {
            urlText = links
        }
        urlFieldFocused = true
        if retriesOnAppear {
            retriesOnAppear = false
            submit()
        }
    }

    private func appendLinks(from text: String) -> Bool {
        guard !isSubmitting else { return false }
        let dropped = ViewModel.extractURLs(from: text)
        guard !dropped.isEmpty else { return false }
        let existing = ViewModel.extractURLs(from: urlText)
        let merged = existing + dropped.filter { !existing.contains($0) }
        urlText = merged.joined(separator: "\n")
        return true
    }

    private func submit() {
        guard !isSubmitting, linkCount > 0 else { return }
        let text = urlText
        let configuration = draft.queuedConfiguration()
        isSubmitting = true
        issues = []
        submitTask = Task { @MainActor in
            let result = await model.startNewDownloads(from: text, configuration: configuration)
            guard !Task.isCancelled else { return }
            finish(with: result)
        }
    }

    private func finish(with result: NewDownloadResult) {
        isSubmitting = false
        guard !result.wasCancelled else { return }
        startedCount += result.startedCount
        if result.isCompleteSuccess {
            // 全部开始了：收起，资料库里已经能看到正在下载的条目。
            dismiss()
            return
        }
        // 已开始的链接从输入框移除；没能开始的留下，修好后一键重试。
        urlText = result.remainingLinks.joined(separator: "\n")
        issues = result.issues
    }

    private func cancel() {
        if isSubmitting { model.cancelParse() }
        dismiss()
    }
}

/// 新建下载里的画质选择：给人看的是档位名，传给下载器的选择表达式留在这里。
private enum NewDownloadQuality: String, CaseIterable, Identifiable {
    case best
    case upTo1080p
    case upTo720p

    var id: String { rawValue }

    var selector: String {
        switch self {
        case .best: return "best"
        case .upTo1080p: return "bv*[height<=1080]+ba/b[height<=1080]"
        case .upTo720p: return "bv*[height<=720]+ba/b[height<=720]"
        }
    }

    var localizationKey: String {
        switch self {
        case .best: return L.Download.qualityBestAvailable
        case .upTo1080p: return L.Download.quality1080p
        case .upTo720p: return L.Download.quality720p
        }
    }

    init(selector: String) {
        self = Self.allCases.first(where: { $0.selector == selector }) ?? .best
    }
}

/// 结果列表里的一行：哪个链接、为什么、怎么办。
private struct NewDownloadIssueRow: View {
    let issue: NewDownloadIssue
    let actionTitle: String?
    let isBusy: Bool
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.md) {
            Image(systemName: issue.keepsLink ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(issue.keepsLink ? Color.orange : Color.secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Spacing.xxs) {
                if let heading {
                    Text(heading)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(issue.reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .help(issue.detail ?? issue.reason)

            Spacer(minLength: Spacing.md)

            if let actionTitle {
                Button(actionTitle, action: action)
                    .disabled(isBusy)
            }
        }
    }

    private var heading: String? {
        var parts: [String] = []
        if let title = issue.title, !title.isEmpty { parts.append(title) }
        if !issue.host.isEmpty { parts.append(issue.host) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
