import SwiftUI
#if canImport(MoongateCore)
import MoongateCore
#endif

// MARK: - 存储

extension SettingsView {
    @ViewBuilder
    var storagePane: some View {
        componentsSection
        storageSection
    }

    // MARK: 下载组件

    /// 只说结果：能不能下载。具体缺什么、怎么装，在主窗口的组件面板里处理，
    /// 而且只有点了安装才会下载。
    private var componentsSection: some View {
        Section {
            LabeledContent {
                Button(localizer.t(componentActionTitleKey)) {
                    openComponentSetup()
                }
                .disabled(componentStatus == .checking)
            } label: {
                componentStatusLabel
            }
            .task {
                await refreshComponentStatus()
            }
        } header: {
            Text(localizer.t(L.Settings.componentsSection))
        } footer: {
            Text(localizer.t(L.Settings.componentsFooter))
        }
    }

    @ViewBuilder
    private var componentStatusLabel: some View {
        switch componentStatus {
        case .unknown, .checking:
            HStack(spacing: Spacing.md) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(localizer.t(L.Dependency.checkingAccessibility))
                Text(localizer.t(L.Dependency.summaryChecking))
                    .foregroundStyle(.secondary)
            }
        case .ready:
            SettingsStatusLabel(text: localizer.t(L.Settings.componentsReady), tone: .positive)
        case .missing(let count):
            SettingsStatusLabel(text: localizer.t(L.Settings.componentsMissing, count), tone: .warning)
        }
    }

    private var componentActionTitleKey: String {
        if case .missing = componentStatus { return L.Settings.componentsInstall }
        return L.Settings.componentsManage
    }

    /// 只在这台 Mac 上看看组件在不在：不联网，也不安装任何东西。
    private func refreshComponentStatus() async {
        componentStatus = .checking
        let missingCount: Int = await Task.detached(priority: .userInitiated) {
            DependencySetup.missingRequired(from: DependencySetup.check()).count
        }.value
        componentStatus = missingCount == 0 ? .ready : .missing(missingCount)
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
                actionTitle: localizer.t(L.Settings.storageMoveToTrash),
                action: { showDeleteDownloadsConfirm = true }
            )
            .confirmationDialog(
                localizer.t(L.Settings.storageDeleteDownloadsConfirm),
                isPresented: $showDeleteDownloadsConfirm
            ) {
                Button(localizer.t(L.Settings.storageDeleteDownloads), role: .destructive) {
                    deleteAllDownloads()
                }
                Button(localizer.t(L.Common.cancel), role: .cancel) {}
            }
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
    private var appDownloadsDirectoryURL: URL { ViewModel.appDownloadsDirectory }

    private var recognitionCacheURL: URL {
        AppSettings.supportDirectory
            .appendingPathComponent("asr", isDirectory: true)
            .appendingPathComponent("cache", isDirectory: true)
    }

    private var localRecognitionStorageBytes: Int64 {
        (storageSizes["asrModels"] ?? 0) + (storageSizes["vad"] ?? 0)
    }

    private func calculateStorageSizes() async {
        guard !storageCalculating else { return }
        storageCalculating = true
        let supportDir: URL = supportDataURL
        let downloadsDir: URL = appDownloadsDirectoryURL
        let modelsDir: URL = localASRModelStoreURL
        let vadDir: URL = localASRVADStoreURL
        let cacheDir: URL = recognitionCacheURL
        let result: [String: Int64] = await Task.detached(priority: .userInitiated) {
            var sizes: [String: Int64] = [:]
            let modelsSize: Int64 = Self.directorySize(modelsDir)
            let vadSize: Int64 = Self.directorySize(vadDir)
            let cacheSize: Int64 = Self.directorySize(cacheDir)
            sizes["support"] = max(Self.directorySize(supportDir) - modelsSize - vadSize - cacheSize, 0)
            sizes["asrModels"] = modelsSize
            sizes["vad"] = vadSize
            sizes["cache"] = cacheSize
            sizes["downloads"] = Self.directorySize(downloadsDir)
            return sizes
        }.value
        storageSizes = result
        storageCalculating = false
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

    /// 只把月之门自己的下载文件夹移到废纸篓；「下载」里的其他文件不会被触碰。
    private func deleteAllDownloads() {
        do {
            let downloadsDir: URL = appDownloadsDirectoryURL
            guard FileManager.default.fileExists(atPath: downloadsDir.path) else {
                storageFeedback = localizer.t(L.Settings.storageDeleted)
                storageSizes["downloads"] = 0
                return
            }
            var trashedURL: NSURL?
            try FileManager.default.trashItem(at: downloadsDir, resultingItemURL: &trashedURL)
            storageFeedback = localizer.t(L.Settings.storageMovedToTrash)
            storageSizes["downloads"] = 0
            recalculateStorage()
        } catch {
            storageFeedback = localizer.t(L.Settings.storageDeletionFailedPlain)
        }
    }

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

    /// 识别结果的缓存可以随时清掉：之后需要时会重新生成。
    private func clearRecognitionCache() {
        let cacheDirectory: URL = recognitionCacheURL
        do {
            if FileManager.default.fileExists(atPath: cacheDirectory.path) {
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
