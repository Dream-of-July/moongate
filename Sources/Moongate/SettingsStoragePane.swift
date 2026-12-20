import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - 存储与组件

extension SettingsView {
    /// 三段，页名已经说明了内容，所以都不要段标题：保存位置（连同下载的视频占了多少）、
    /// 下载组件（一行摘要，详细的在 sheet 里）、可以腾出来的空间。
    @ViewBuilder
    var storagePane: some View {
        saveLocationSection
        componentsSection
        storageSection
    }

    // MARK: 保存位置

    /// 一行：左边「保存位置 / 已用 12.3 GB」，右边是文件夹名的弹出菜单（像 Safari 的下载位置）。
    /// 新下载和导入放在这里；资料库里已有的视频和已经开始的任务都留在原来的文件夹。
    private var saveLocationSection: some View {
        Section {
            LabeledContent {
                Menu {
                    Button(localizer.t(L.Library.revealInFinder)) {
                        revealDownloadsFolder()
                    }
                    Button(localizer.t(L.Settings.downloadsFolderChange)) {
                        chooseDownloadsFolder()
                    }
                    if draft.downloadsFolderPath != nil {
                        Divider()
                        Button(localizer.t(L.Settings.downloadsFolderRestoreDefault)) {
                            downloadsFolderProblem = nil
                            draft.downloadsFolderPath = nil
                            storageSizes["downloads"] = nil
                            recalculateStorage()
                        }
                    }
                } label: {
                    Text(FileManager.default.displayName(atPath: draftDownloadsFolder.path))
                }
                .fixedSize()
                .help(DownloadsFolder.displayPath(draftDownloadsFolder))
            } label: {
                Label(localizer.t(L.Settings.saveLocation), systemImage: "folder")
                Text(storageSizes["downloads"].map { localizer.t(L.Settings.storageUsed, formattedSize($0)) }
                    ?? localizer.t(L.Settings.storageCalculating))
            }
            if let downloadsFolderProblem {
                SettingsStatusLabel(text: downloadsFolderProblem, tone: .warning)
            }
        } footer: {
            Text(localizer.t(L.Settings.downloadsFolderFooter))
        }
    }

    private var draftDownloadsFolder: URL { DownloadsFolder.current(for: draft) }

    private func chooseDownloadsFolder() {
        #if canImport(AppKit)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = localizer.t(L.Settings.downloadsFolderChoose)
        panel.directoryURL = draftDownloadsFolder
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                applyChosenDownloadsFolder(url)
            }
        }
        #endif
    }

    func applyChosenDownloadsFolder(_ url: URL) {
        switch DownloadsFolder.validate(url) {
        case .success(let folder):
            downloadsFolderProblem = nil
            draft.downloadsFolderPath = DownloadsFolder.storedPath(for: folder)
            storageSizes["downloads"] = nil
            recalculateStorage()
        case .failure(let problem):
            downloadsFolderProblem = localizer.t(Self.messageKey(for: problem))
        }
    }

    static func messageKey(for problem: DownloadsFolder.Problem) -> String {
        switch problem {
        case .cannotCreate: return L.Settings.downloadsFolderCannotCreate
        case .notAFolder: return L.Settings.downloadsFolderNotAFolder
        case .notWritable: return L.Settings.downloadsFolderNotWritable
        case .reserved: return L.Settings.downloadsFolderReserved
        case .overlapsDefault: return L.Settings.downloadsFolderOverlapsDefault
        }
    }

    private func revealDownloadsFolder() {
        switch DownloadsFolder.revealDecision(for: draft) {
        case .show(let directory):
            downloadsFolderProblem = nil
            #if canImport(AppKit)
            NSWorkspace.shared.activateFileViewerSelecting([directory])
            #endif
        case .defaultUnavailable:
            downloadsFolderProblem = localizer.t(L.Settings.downloadsFolderDefaultUnavailable)
        case .chosenUnavailable:
            downloadsFolderProblem = localizer.t(L.Settings.downloadsFolderChosenUnavailable)
        }
    }

    // MARK: 下载组件

    /// 目标体验是「不用管组件」：一行「下载组件 / 自动更新 · 上次检查：今天 18:00」，
    /// 「立即检查」和「详细信息…」（版本、来源、回到上一版，在设置窗口里的 sheet）。
    /// ffmpeg 正常时这里什么也不说；缺了或不能压字幕时才出现一行和「安装…」。
    /// 看这一页只在这台 Mac 上看看：不联网，也不安装任何东西。
    private var componentsSection: some View {
        Section {
            if model.components.isEnabled {
                componentsSummaryRow
            }
            if model.components.ffmpegRowState.offersInstall {
                ffmpegRow
            }
        }
        .task {
            await refreshComponentStatus()
        }
    }

    private var componentsSummaryRow: some View {
        let service = model.components
        let rows = DownloadComponentRowState.rows(statuses: service.statuses, ffmpeg: service.ffmpegLocation)
            .filter { $0.managedID != nil }
        return VStack(alignment: .leading, spacing: Spacing.xs) {
            LabeledContent {
                // 两个图标按钮：立即检查、详细信息（文字在悬停和读屏里）。
                HStack(spacing: Spacing.md) {
                    Button {
                        Task { await checkAllComponentsNow(rows) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .imageScale(.large)
                    }
                    .buttonStyle(.borderless)
                    .help(localizer.t(L.Components.checkNow))
                    .accessibilityLabel(localizer.t(L.Components.checkNow))
                    .disabled(service.manualOperation != nil || !rows.contains(where: \.canCheckNow))
                    Button {
                        showComponentDetails = true
                    } label: {
                        Image(systemName: "info.circle")
                            .imageScale(.large)
                    }
                    .buttonStyle(.borderless)
                    .help(localizer.t(L.Components.details).replacingOccurrences(of: "…", with: ""))
                    .accessibilityLabel(localizer.t(L.Components.details).replacingOccurrences(of: "…", with: ""))
                }
            } label: {
                Label(localizer.t(L.Components.sectionTitle), systemImage: "shippingbox")
                Text(DownloadComponentRowState.summary(rows: rows, t: { localizer.t($0) }, formatDate: componentCheckDate))
            }
            if service.manualOperation != nil {
                HStack(spacing: Spacing.md) {
                    ProgressView(value: service.manualOperation?.fraction ?? 0)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: Layout.settingsProgressWidth * 2)
                    Text(localizer.t(L.Components.checking))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            } else if service.manualResults.values.contains(where: \.isFailure) {
                SettingsStatusLabel(text: localizer.t(L.Components.resultFailedPlain), tone: .warning)
            }
        }
    }

    /// 一个一个查：同一时间只有一次手动操作（ComponentService 自己也这样守着）。
    private func checkAllComponentsNow(_ rows: [DownloadComponentRowState]) async {
        for row in rows where row.canCheckNow {
            guard let id = row.managedID else { continue }
            await model.components.checkNow(id)
        }
    }

    /// 「今天 18:00」这样的写法，跟着界面语言。
    private func componentCheckDate(_ date: Date) -> String {
        DownloadComponentRowState.checkDateText(date, language: localizer.resolved)
    }

    /// 只在这台 Mac 上看看：不联网，也不安装任何东西。ffmpeg 的两个问题（有没有、能不能压字幕）
    /// 由同一个服务回答；能压字幕的那个与 DependencySetup、压制器同一口径（见 ComponentService.standard）。
    private func refreshComponentStatus() async {
        if model.components.isEnabled {
            await model.components.refreshStatuses()
        } else {
            await model.components.refreshFFmpeg()
        }
    }

    /// 写用途不写工具名（工具名在悬停提示里）。缺了：两件事都要用它，要用 Homebrew 装；
    /// 有但不能压字幕：要装完整版。
    private var ffmpegRow: some View {
        let state = model.components.ffmpegRowState
        return LabeledContent {
            Button(localizer.t(L.Settings.componentsInstall)) {
                openComponentSetup()
            }
        } label: {
            Text(localizer.t(L.Dependency.purposeFfmpeg))
                .help("ffmpeg")
            SettingsWarningLine(text: localizer.t(state.needsFullForBurning
                ? L.Components.ffmpegCannotBurn
                : L.Components.ffmpegMissing))
        }
    }

    /// 组件窗开在设置窗口上（决定在哪个窗口开始，就在哪个窗口做完）：先把草稿落盘，
    /// 安装期间不该有悬而未决的保存。
    private func openComponentSetup() {
        guard commitDraftImmediately() else { return }
        showComponentSetup = true
    }

    // MARK: 占用空间

    /// 能腾的只有这两样：识别模型在「语音识别」页管，这里给个入口；字幕缓存只能在这里清。
    private var storageSection: some View {
        Section {
            // 模型只在「语音识别」页管：这里只有大小和一个过去的箭头。
            storageRow(
                title: localizer.t(L.Settings.storageLocalRecognitionFiles),
                systemImage: "waveform",
                size: storageSizes.isEmpty ? nil : localRecognitionStorageBytes,
                actionTitle: localizer.t(L.Models.manageInRecognition),
                actionSymbol: "arrow.forward.circle",
                actionNeedsContent: false,
                action: { selectedPane = .recognition }
            )
            storageRow(
                title: localizer.t(L.Settings.storageCache),
                systemImage: "internaldrive",
                size: storageSizes["cache"],
                actionTitle: localizer.t(L.Settings.storageClearCacheEllipsis),
                action: { showClearCacheConfirm = true }
            )
            .confirmationDialog(
                localizer.t(L.Settings.storageClearCacheConfirm),
                isPresented: $showClearCacheConfirm
            ) {
                Button(localizer.t(L.Settings.storageClearCache), role: .destructive) {
                    clearRecognitionCache()
                }
                Button(localizer.t(L.Common.cancel), role: .cancel) {}
            } message: {
                Text(localizer.t(L.Settings.storageClearCacheMessage))
            }
            if let storageProblem {
                SettingsStatusLabel(text: storageProblem, tone: .warning)
            }
        }
        .task {
            await calculateStorageSizes()
        }
    }

    private func storageRow(
        title: String,
        systemImage: String,
        size: Int64?,
        actionTitle: String?,
        actionSymbol: String? = nil,
        actionNeedsContent: Bool = true,
        action: (() -> Void)?
    ) -> some View {
        LabeledContent {
            HStack(spacing: Spacing.lg) {
                if let size {
                    Text(formattedSize(size))
                        .monospacedDigit()
                } else {
                    Text(localizer.t(L.Settings.storageCalculating))
                }
                if let action, let actionTitle {
                    if let actionSymbol {
                        Button(action: action) {
                            Image(systemName: actionSymbol)
                                .imageScale(.large)
                        }
                        .buttonStyle(.borderless)
                        .help(actionTitle)
                        .accessibilityLabel(actionTitle)
                    } else {
                        // 行内按钮只是打开确认框，红色的「破坏性」样式留给确认框里的按钮。
                        Button(actionTitle, action: action)
                            .disabled(actionNeedsContent && (size ?? 0) == 0)
                    }
                }
            }
        } label: {
            Label(title, systemImage: systemImage)
        }
    }

    /// The default folder and, when a different one is chosen, that one too: videos downloaded
    /// before the change stay where they were. Folders that hold each other are counted once.
    private var downloadFolderURLs: [URL] {
        DownloadsFolder.libraryFolders(current: draftDownloadsFolder, defaultURL: ViewModel.appDownloadsDirectory)
    }

    private var recognitionCacheURL: URL {
        AppSettings.supportDirectory
            .appendingPathComponent("asr", isDirectory: true)
            .appendingPathComponent("cache", isDirectory: true)
    }

    /// LRCLIB's answers for songs (参考公开歌词). Counted and cleared with the
    /// recognition cache: both are rebuilt when needed.
    private var lyricsCacheURL: URL { LyricsReferenceStage.defaultCacheDirectory }

    private var localRecognitionStorageBytes: Int64 {
        (storageSizes["asrModels"] ?? 0) + (storageSizes["vad"] ?? 0)
    }

    private func calculateStorageSizes() async {
        guard !storageCalculating else { return }
        storageCalculating = true
        let downloadDirs: [URL] = downloadFolderURLs
        let modelsDir: URL = localASRModelStoreURL
        let vadDir: URL = localASRVADStoreURL
        let cacheDir: URL = recognitionCacheURL
        let lyricsCacheDir: URL = lyricsCacheURL
        let result: [String: Int64] = await Task.detached(priority: .userInitiated) {
            var sizes: [String: Int64] = [:]
            // Half-done model downloads are hidden files; they take space all the same.
            let modelsSize: Int64 = Self.directorySize(modelsDir, includingHiddenFiles: true)
            let vadSize: Int64 = Self.directorySize(vadDir)
            let cacheSize: Int64 = Self.directorySize(cacheDir) + Self.directorySize(lyricsCacheDir)
            sizes["asrModels"] = modelsSize
            sizes["vad"] = vadSize
            sizes["cache"] = cacheSize
            sizes["downloads"] = downloadDirs.reduce(0) { $0 + Self.directorySize($1) }
            return sizes
        }.value
        storageCalculating = false
        // The folder changed while this pass ran (its own request was dropped above):
        // keep the other sizes, but measure the downloads again instead of showing the old folder's.
        if downloadFolderURLs != downloadDirs {
            var fresh = result
            fresh["downloads"] = nil
            storageSizes = fresh
            await calculateStorageSizes()
        } else {
            storageSizes = result
        }
    }

    private static nonisolated func directorySize(_ url: URL, includingHiddenFiles: Bool = false) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey],
            options: includingHiddenFiles ? [] : [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            do {
                let values = try fileURL.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
                total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
            } catch {
                // 读不到的文件跳过
            }
        }
        return total
    }

    private func formattedSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: bytes)
    }

    private func recalculateStorage() {
        Task { await calculateStorageSizes() }
    }

    // MARK: 清除缓存

    /// 识别结果和查过的歌词都可以随时清掉：之后需要时会重新生成、重新查。
    private func clearRecognitionCache() {
        do {
            for cacheDirectory in [recognitionCacheURL, lyricsCacheURL]
            where FileManager.default.fileExists(atPath: cacheDirectory.path) {
                try FileManager.default.removeItem(at: cacheDirectory)
            }
            storageSizes["cache"] = 0
            storageProblem = nil
            recalculateStorage()
        } catch {
            // 成功不另说（数字变成 0 就是回答）；失败在这一段里说，不带系统原始错误。
            storageProblem = localizer.t(L.Settings.storageDeletionFailedPlain)
        }
    }
}
