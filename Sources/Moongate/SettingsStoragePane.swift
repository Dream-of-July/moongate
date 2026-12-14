import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - 存储与组件

extension SettingsView {
    @ViewBuilder
    var storagePane: some View {
        saveLocationSection
        componentsSection
        storageSection
    }

    // MARK: 保存位置

    /// 新下载和导入放在哪里。资料库里已有的视频和已经开始的任务都留在原来的文件夹。
    private var saveLocationSection: some View {
        Section {
            LabeledContent(localizer.t(L.Settings.saveLocation)) {
                Text(DownloadsFolder.displayPath(draftDownloadsFolder))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(draftDownloadsFolder.path)
            }
            HStack(spacing: Spacing.md) {
                Spacer(minLength: 0)
                Button(localizer.t(L.Settings.downloadsFolderChange)) {
                    chooseDownloadsFolder()
                }
                Button(localizer.t(L.Library.revealInFinder)) {
                    revealDownloadsFolder()
                }
                if draft.downloadsFolderPath != nil {
                    Button(localizer.t(L.Settings.downloadsFolderRestoreDefault)) {
                        downloadsFolderProblem = nil
                        draft.downloadsFolderPath = nil
                        storageSizes["downloads"] = nil
                        recalculateStorage()
                    }
                }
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
        let directory: URL = draftDownloadsFolder
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if canImport(AppKit)
        NSWorkspace.shared.activateFileViewerSelecting([directory])
        #endif
    }

    // MARK: 下载组件

    /// yt-dlp and deno: version, where they come from, when they were last checked, and the
    /// two manual actions. ffmpeg stays from Homebrew; when it is missing the existing
    /// component sheet explains how to install it. Looking here never installs anything.
    private var componentsSection: some View {
        Section {
            if model.components.isEnabled {
                ManagedComponentRows(service: model.components)
            }
            ffmpegRow
        } header: {
            Text(localizer.t(L.Components.sectionTitle))
        } footer: {
            Text(localizer.t(L.Components.ffmpegFooter))
        }
        .task {
            await refreshComponentStatus()
        }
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

    /// One check for both questions (is there an ffmpeg, can it burn subtitles), so the row
    /// shows 「来自 Homebrew」 only when one is there and says when burning needs ffmpeg-full.
    private var ffmpegRow: some View {
        let state = model.components.ffmpegRowState
        return LabeledContent {
            if state.offersInstall {
                Button(localizer.t(L.Settings.componentsInstall)) {
                    openComponentSetup()
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(localizer.t(L.Dependency.purposeFfmpeg))
                    .help("ffmpeg")
                Text("ffmpeg · " + localizer.t(state.sourceKey))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if state.needsFullForBurning {
                    Text(localizer.t(L.Components.ffmpegCannotBurn))
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    /// 组件面板由主窗口呈现：先保存草稿，再把设置收起、把主窗口带到前面。
    /// 主窗口关着也一样：这里自己关掉设置窗口，不靠主窗口去响应 showSettings。
    private func openComponentSetup() {
        guard commitDraftImmediately() else { return }
        model.requestDependencySetup()
        // requestDependencySetup 保存失败时会写 settingsNotice 并保持设置打开。
        guard model.settingsNotice == nil else { return }
        closeSettingsRevealingMainWindow()
    }

    // MARK: 占用空间

    private var storageSection: some View {
        Section {
            storageRow(
                title: localizer.t(L.Settings.storageDownloadedVideos),
                size: storageSizes["downloads"],
                actionTitle: nil,
                action: nil
            )
            storageRow(
                title: localizer.t(L.Settings.storageLocalRecognitionFiles),
                size: storageSizes.isEmpty ? nil : localRecognitionStorageBytes,
                actionTitle: localizer.t(L.Settings.storageDeleteEllipsis),
                action: { showDeleteModelsConfirm = true }
            )
            .confirmationDialog(
                localizer.t(L.Settings.storageDeleteLocalRecognitionFilesConfirm),
                isPresented: $showDeleteModelsConfirm
            ) {
                Button(localizer.t(L.Settings.storageDeleteLocalRecognitionFiles), role: .destructive) {
                    deleteAllLocalRecognitionAssets()
                }
                Button(localizer.t(L.Common.cancel), role: .cancel) {}
            } message: {
                // 和「语音识别」页删除单个模型同一套判断：还有任务要用时先说清楚后果。
                if localRecognitionFilesAreInUse {
                    Text(localizer.t(L.Models.storageInUse))
                }
            }
            storageRow(
                title: localizer.t(L.Settings.storageCache),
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
            }
            storageRow(
                title: localizer.t(L.Settings.storageSupportData),
                size: storageSizes["support"],
                actionTitle: nil,
                action: nil
            )
            .task {
                await calculateStorageSizes()
            }
        } header: {
            Text(localizer.t(L.Settings.storageSection))
        } footer: {
            Text(storageFeedback ?? localizer.t(L.Settings.storageFooter))
        }
    }

    private func storageRow(
        title: String,
        size: Int64?,
        actionTitle: String?,
        action: (() -> Void)?
    ) -> some View {
        LabeledContent(title) {
            HStack(spacing: Spacing.lg) {
                if let size {
                    Text(formattedSize(size))
                        .monospacedDigit()
                } else {
                    Text(localizer.t(L.Settings.storageCalculating))
                }
                if let action, let actionTitle {
                    // 行内按钮只是打开确认框，红色的「破坏性」样式留给确认框里的按钮。
                    Button(actionTitle, action: action)
                        .disabled((size ?? 0) == 0)
                }
            }
        }
    }

    private var supportDataURL: URL { AppSettings.supportDirectory }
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

    /// Unfinished tasks that would still run one of the models in the models folder.
    private var localRecognitionFilesAreInUse: Bool {
        !ASRModelUsage.tasks(usingModelsIn: localASRModelStoreURL, in: model.queue.items).isEmpty
    }

    private var localRecognitionStorageBytes: Int64 {
        (storageSizes["asrModels"] ?? 0) + (storageSizes["vad"] ?? 0)
    }

    private func calculateStorageSizes() async {
        guard !storageCalculating else { return }
        storageCalculating = true
        let supportDir: URL = supportDataURL
        let downloadDirs: [URL] = downloadFolderURLs
        let modelsDir: URL = localASRModelStoreURL
        let vadDir: URL = localASRVADStoreURL
        let cacheDir: URL = recognitionCacheURL
        let lyricsCacheDir: URL = lyricsCacheURL
        let result: [String: Int64] = await Task.detached(priority: .userInitiated) {
            var sizes: [String: Int64] = [:]
            let modelsSize: Int64 = Self.directorySize(modelsDir)
            let vadSize: Int64 = Self.directorySize(vadDir)
            let cacheSize: Int64 = Self.directorySize(cacheDir) + Self.directorySize(lyricsCacheDir)
            sizes["support"] = max(Self.directorySize(supportDir) - modelsSize - vadSize - cacheSize, 0)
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

    private static nonisolated func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey],
            options: [.skipsHiddenFiles]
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

    // MARK: 删除

    /// 本机识别用到的文件作为一个整体删除；它由哪些文件组成不在界面上展开。
    private func deleteAllLocalRecognitionAssets() {
        let fileManager = FileManager.default
        let modelDirectory: URL = localASRModelStoreURL
        let helperDirectory: URL = localASRVADStoreURL

        do {
            if fileManager.fileExists(atPath: modelDirectory.path) {
                try fileManager.removeItem(at: modelDirectory)
            }
            if fileManager.fileExists(atPath: helperDirectory.path) {
                try fileManager.removeItem(at: helperDirectory)
            }

            draft.localASRModelID = ""
            draft.localASRModelPath = ""
            draft.localASRVADModelPath = ""
            draft.localASREnabled = false
            if draft.subtitleRecognitionMode == .alwaysLocal {
                draft.subtitleRecognitionMode = .automatic
            }
            _ = commitDraftImmediately()

            localASRModelCatalogVersion += 1
            storageSizes["asrModels"] = 0
            storageSizes["vad"] = 0
            storageFeedback = localizer.t(L.Settings.storageLocalRecognitionFilesDeleted)
            model.settingsNotice = nil
            recalculateStorage()
        } catch {
            // 给出可以照做的提示，不暴露内部位置或原始的文件系统错误。
            storageFeedback = localizer.t(L.Settings.storageLocalRecognitionFilesDeletionFailed)
        }
    }

    /// 识别结果和查过的歌词都可以随时清掉：之后需要时会重新生成、重新查。
    private func clearRecognitionCache() {
        do {
            for cacheDirectory in [recognitionCacheURL, lyricsCacheURL]
            where FileManager.default.fileExists(atPath: cacheDirectory.path) {
                try FileManager.default.removeItem(at: cacheDirectory)
            }
            storageSizes["cache"] = 0
            storageFeedback = localizer.t(L.Settings.storageCacheCleared)
            recalculateStorage()
        } catch {
            storageFeedback = localizer.t(L.Settings.storageDeletionFailedPlain)
        }
    }
}
