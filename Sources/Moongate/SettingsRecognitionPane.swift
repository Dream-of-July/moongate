import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
import UniformTypeIdentifiers
#if canImport(MoongateCore)
import MoongateCore
#endif

/// The models on the Recognition page, read off the main thread: checking an installed
/// model reads its whole file the first time.
@MainActor
final class RecognitionModelList: ObservableObject {
    struct Snapshot: Equatable {
        var entries: [ASRModelCatalogEntry]
        var custom: [ASRModelInfo]
        var installedBytes: Int64
        /// Free space each model that does not fit would need (what the check compares).
        var requiredFreeBytes: [String: Int64] = [:]
        /// Bytes still missing for each model an earlier download left half done (a quit, a
        /// dropped connection): its Download button says it continues.
        var remainingBytesToResume: [String: Int64] = [:]
        /// Half-done downloads in the models folder, any model's: hidden files that only
        /// "Delete All" removes.
        var partialDownloadBytes: Int64 = 0
    }

    @Published private(set) var snapshot: Snapshot?
    private var generation = 0

    func reload(directoryURL: URL) {
        generation += 1
        let generation = generation
        Task { [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                let library = ASRModelLibrary.withAddedModels(directoryURL: directoryURL)
                let entries = library.entries()
                var required: [String: Int64] = [:]
                var remaining: [String: Int64] = [:]
                for entry in entries where !entry.isInstalled {
                    let store = library.store(for: entry.model)
                    if entry.installState == .insufficientDiskSpace {
                        required[entry.id] = store.requiredFreeBytes(for: entry.model)
                    }
                    let resumable = store.resumableBytes(for: entry.model)
                    if resumable > 0 {
                        remaining[entry.id] = max(entry.model.sizeBytes - resumable, 0)
                    }
                }
                return Snapshot(
                    entries: entries,
                    custom: library.custom,
                    installedBytes: library.installedBytes(),
                    requiredFreeBytes: required,
                    remainingBytesToResume: remaining,
                    partialDownloadBytes: library.partialDownloadBytes()
                )
            }.value
            guard let self, generation == self.generation else { return }
            self.snapshot = snapshot
        }
    }
}

// MARK: - 语音识别

extension SettingsView {
    /// 模型列表（最后一行是「添加模型…」）、自己添加的模型（有才出现）、云端识别、全部删除。
    @ViewBuilder
    var recognitionModelsPane: some View {
        Section {
            Toggle(isOn: Binding(get: { draft.distinguishVoices }, set: { enabled in
                voiceFailure = false
                guard enabled else { draft.distinguishVoices = false; return }
                installingVoices = true
                Task {
                    defer { installingVoices = false }
                    do {
                        try await Conversation.install()
                        draft.distinguishVoices = true
                    } catch { voiceFailure = true }
                }
            })) {
                HStack {
                    Text(localizer.t(L.Models.voices))
                    if installingVoices { ProgressView().controlSize(.small) }
                }
            }
            .disabled(installingVoices)
        } footer: {
            Text(localizer.t(voiceFailure ? L.Models.voiceFailure : L.Models.voiceHint))
        }
        recognitionModelListSection
        if let snapshot = recognitionModels.snapshot {
            reviewedModelSection(snapshot)
        }
        if showsCustomRecognitionModelsSection {
            customRecognitionModelsSection
        }
        cloudRecognitionServiceSection
        if let snapshot = recognitionModels.snapshot, snapshot.installedBytes + snapshot.partialDownloadBytes > 0 {
            deleteAllRecognitionModelsSection
        }
    }

    @ViewBuilder
    private func reviewedModelSection(_ snapshot: RecognitionModelList.Snapshot) -> some View {
        let available = reviewedModels.filter { item in
            guard let metadata = item.metadata else { return false }
            return !snapshot.entries.contains { $0.id == metadata.modelID && $0.isInstalled }
        }
        let ready = reviewedRuntimePath != nil && reviewedRuntimePath == availableLocalASRRuntimePath
        if !available.isEmpty {
            Section {
                ForEach(available) { item in
                    if let metadata = item.metadata {
                        let update = snapshot.custom.contains { item.matches($0.downloadURL) }
                        LabeledContent {
                            recognitionModelIconButton(
                                update ? L.Models.catalogUpdate : L.Models.download,
                                systemImage: update ? "arrow.triangle.2.circlepath" : "arrow.down.circle"
                            ) {
                                downloadRecognitionModelFromLink(metadata)
                            }
                            .disabled(!ready || localRecognitionDownload.isRunning)
                        } label: {
                            VStack(alignment: .leading, spacing: Spacing.xs) {
                                Text(item.name)
                                Text([localizer.t(update ? L.Models.catalogUpdate : L.Models.catalogNew),
                                      catalogLanguage(item.language), formattedModelSize(item.size)]
                                      .joined(separator: " · "))
                                    .foregroundStyle(.secondary).font(.caption)
                            }
                        }
                    }
                }
            } header: {
                Text(localizer.t(L.Models.catalogTitle))
            } footer: {
                if !ready {
                    Text(localizer.t(L.Models.catalogNeedsRuntime))
                        .help(localizer.t(L.Models.catalogRuntimeVersion))
                        .accessibilityHint(localizer.t(L.Models.catalogRuntimeVersion))
                }
            }
            .task(id: availableLocalASRRuntimePath) {
                let path = availableLocalASRRuntimePath
                let supported = await Task.detached { ReviewedModel.supportsRuntime(at: path) }.value
                guard !Task.isCancelled else { return }
                reviewedRuntimePath = supported ? path : nil
            }
        }
    }

    private func catalogLanguage(_ language: String) -> String {
        switch language {
        case "en": localizer.t(L.Models.languageEnglish)
        case "ja": localizer.t(L.Models.catalogJapanese)
        case "zh": localizer.t(L.Models.catalogChinese)
        default: localizer.t(L.Models.languageMultilingual)
        }
    }

    // MARK: 添加模型

    /// 列表的最后一行：从这台 Mac 上选文件，或从 Hugging Face 链接下载。
    private var addRecognitionModelRow: some View {
        HStack(spacing: Spacing.md) {
            Spacer(minLength: 0)
            if modelImportInProgress {
                ProgressView().controlSize(.small)
                Text(localizer.t(L.Models.importing))
                    .foregroundStyle(.secondary)
            }
            // 一个加号：添加模型只有这两种方式，菜单项自己说明。
            Menu {
                Button {
                    chooseRecognitionModelFile()
                } label: {
                    Label(localizer.t(L.Models.addFile), systemImage: "doc")
                }
                Button {
                    modelLinkImport = RecognitionModelLinkImport()
                } label: {
                    Label(localizer.t(L.Models.addLink), systemImage: "link")
                }
                .disabled(localRecognitionDownload.isRunning)
            } label: {
                Image(systemName: "plus")
                    .accessibilityLabel(addRecognitionModelTitle)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(addRecognitionModelTitle)
            .disabled(modelImportInProgress)
        }
        .sheet(isPresented: modelLinkImportBinding) {
            RecognitionModelLinkSheet(
                state: Binding(
                    get: { modelLinkImport ?? RecognitionModelLinkImport() },
                    set: { modelLinkImport = $0 }
                ),
                requiredSpace: { formattedModelSize(HuggingFaceModelImporter.requiredFreeBytes(for: $0, modelsDirectory: localASRModelStoreURL)) },
                downloadIsBusy: localRecognitionDownload.isRunning,
                check: checkRecognitionModelLink,
                download: { metadata in
                    modelLinkImport = nil
                    downloadRecognitionModelFromLink(metadata)
                },
                cancel: { modelLinkImport = nil }
            )
            .environmentObject(localizer)
        }
    }

    /// "添加模型", without the ellipsis a menu title carries.
    private var addRecognitionModelTitle: String {
        localizer.t(L.Models.addMenu).replacingOccurrences(of: "…", with: "")
    }

    // MARK: 自己添加的模型

    /// 只在有自己添加的模型、或链接下载正在进行（或失败待重试）时出现。
    private var showsCustomRecognitionModelsSection: Bool {
        guard let snapshot = recognitionModels.snapshot else { return false }
        return !customRecognitionModelRows(snapshot).isEmpty || pendingLinkDownload(snapshot) != nil
    }

    /// 自己添加的模型和内置的一样能用、能删。
    private var customRecognitionModelsSection: some View {
        Section {
            if let snapshot = recognitionModels.snapshot {
                ForEach(customRecognitionModelRows(snapshot)) { row in
                    recognitionModelRow(row)
                }
                if let metadata = pendingLinkDownload(snapshot) {
                    pendingLinkDownloadRow(metadata)
                }
            }
        } header: {
            Text(localizer.t(L.Models.customSection))
        } footer: {
            Text(localizer.t(L.Models.customFooter))
        }
    }

    // MARK: 全部删除（原在「存储与组件」）

    private var deleteAllRecognitionModelsSection: some View {
        Section {
            HStack {
                Spacer(minLength: 0)
                // 行内按钮只是打开确认框，红色的「破坏性」样式留给确认框里的按钮。
                Button(localizer.t(L.Models.deleteAll)) {
                    showDeleteModelsConfirm = true
                }
                // Deleting the folder under a running download would only make it fail at the
                // end: cancel the download first.
                .disabled(localRecognitionDownload.isRunning)
            }
            .confirmationDialog(
                localizer.t(L.Models.deleteAllConfirmTitle),
                isPresented: $showDeleteModelsConfirm
            ) {
                Button(localizer.t(L.Models.delete), role: .destructive) {
                    deleteAllLocalRecognitionAssets()
                }
                Button(localizer.t(L.Common.cancel), role: .cancel) {}
            } message: {
                // 和删除单个模型同一套判断：还有任务要用时先说清楚后果。
                Text(localizer.t(localRecognitionFilesAreInUse ? L.Models.storageInUse : L.Models.deleteAllConfirmMessage))
            }
        }
    }

    /// Unfinished tasks that would still run one of the models in the models folder.
    private var localRecognitionFilesAreInUse: Bool {
        !ASRModelUsage.tasks(usingModelsIn: localASRModelStoreURL, in: model.queue.items).isEmpty
    }

    /// 识别模型作为一个整体删除；它由哪些文件组成不在界面上展开。
    private func deleteAllLocalRecognitionAssets() {
        recognitionModelProblem = nil
        do {
            try LocalRecognitionReadiness.removeAllRecognitionFiles()
        } catch {
            // 给出可以照做的提示，不暴露内部位置或原始的文件系统错误。
            recognitionModelProblem = localizer.t(L.Models.deleteFailed)
            localASRModelCatalogVersion += 1
            return
        }
        draft = LocalRecognitionReadiness.settingsWithoutRecognitionFiles(draft)
        _ = commitDraftImmediately()
        localASRModelCatalogVersion += 1
        storageSizes["asrModels"] = nil
        storageSizes["vad"] = nil
    }

    private var modelLinkImportBinding: Binding<Bool> {
        Binding(
            get: { modelLinkImport != nil },
            set: { if !$0 { modelLinkImport = nil } }
        )
    }

    // MARK: Hugging Face 链接

    /// 先只问大小和校验和（HEAD），确认后才下载。同一个文件已经添加过的，直接切过去。
    func checkRecognitionModelLink(_ text: String) {
        guard let link = HuggingFaceModelLink.parse(text) else {
            modelLinkImport?.phase = .failed(L.Models.linkInvalid)
            return
        }
        modelLinkImport?.phase = .checking
        let directory = localASRModelStoreURL
        let userAgent = "Moongate/\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0")"
        Task { @MainActor in
            let result: Result<HuggingFaceModelMetadata, Error>
            do {
                result = .success(try await HuggingFaceModelMetadataClient(userAgent: userAgent).metadata(for: link))
            } catch {
                result = .failure(error)
            }
            // Closed, or the link was edited while checking: this answer is stale.
            guard modelLinkImport?.phase == .checking, modelLinkImport?.text == text else { return }
            switch result {
            case .success(let metadata):
                // Checking a model already added reads its whole file the first time: not
                // on the main thread.
                let (installedPath, hasRoom) = await Task.detached(priority: .userInitiated) {
                    let library = ASRModelLibrary.withAddedModels(directoryURL: directory, builtIn: ASRModelManifest(models: []))
                    return (
                        library.installedPath(id: metadata.modelID),
                        HuggingFaceModelImporter.hasRoom(for: metadata, modelsDirectory: directory)
                    )
                }.value
                guard modelLinkImport?.phase == .checking, modelLinkImport?.text == text else { return }
                if let installedPath {
                    modelLinkImport = nil
                    draft = RecognitionModelChoice.settings(
                        draft,
                        afterModelListDownload: .init(modelID: metadata.modelID, installedPath: installedPath)
                    )
                    return
                }
                modelLinkImport?.phase = hasRoom ? .confirming(metadata) : .failed(L.Models.importNoSpace)
            case .failure(let error):
                modelLinkImport?.phase = .failed(Self.linkMessageKey(for: error))
            }
        }
    }

    nonisolated static func linkMessageKey(for error: Error) -> String {
        switch error as? HuggingFaceLinkError {
        case .invalidLink?: return L.Models.linkInvalid
        case .needsLogin?: return L.Models.linkNeedsLogin
        case .notFound?: return L.Models.linkNotFound
        case .noChecksum?: return L.Models.linkNoChecksum
        case .tooLarge?: return L.Models.linkTooLarge
        case .tooSmall?: return L.Models.importNotModel
        case .network?, nil: return L.Models.linkNetwork
        }
    }

    /// 走和内置模型同一个下载：关掉设置也会下完，可以取消、失败可以重试，下完切到这个模型。
    func downloadRecognitionModelFromLink(_ metadata: HuggingFaceModelMetadata) {
        guard !localRecognitionDownload.isRunning else { return }
        clearLocalRecognitionInstallFailure()
        recognitionModelProblem = nil
        let storeURL = localASRModelStoreURL
        let model = model
        let reportNotAModel: @MainActor () -> Void = { [self] in
            recognitionModelProblem = localizer.t(L.Models.importNotModel)
        }
        localRecognitionDownload.start(
            modelID: metadata.modelID,
            request: .init(
                capabilityRequest: nil,
                targetMode: localRecognitionTargetMode,
                origin: .modelList,
                addedFromLink: metadata
            ),
            install: { _, progress in
                do {
                    return try await HuggingFaceModelImporter.install(metadata, modelsDirectory: storeURL, progress: progress)
                } catch CustomASRModelError.notAModel {
                    await reportNotAModel()
                    throw CustomASRModelError.notAModel
                }
            },
            finishUnattended: { outcome, request in
                Self.applyFinishedLocalRecognitionDownload(outcome, request: request, to: model)
            }
        )
    }

    /// The link download in progress or failed, until its model is in the list.
    private func pendingLinkDownload(_ snapshot: RecognitionModelList.Snapshot) -> HuggingFaceModelMetadata? {
        let download = localRecognitionDownload
        guard let metadata = download.request?.addedFromLink, download.modelID == metadata.modelID else { return nil }
        switch download.phase {
        case .downloading, .cancelling, .failed:
            return metadata
        case .idle, .finished:
            return nil
        }
    }

    private func pendingLinkDownloadRow(_ metadata: HuggingFaceModelMetadata) -> some View {
        let download = localRecognitionDownload
        return LabeledContent {
            switch download.phase {
            case .downloading(let fraction):
                HStack(spacing: Spacing.sm) {
                    ProgressView(value: fraction ?? 0)
                        .frame(width: Layout.settingsProgressWidth)
                    cancelDownloadButton { cancelLocalRecognitionInstall() }
                }
            case .failed:
                HStack(spacing: Spacing.sm) {
                    recognitionModelIconButton(L.Common.retry, systemImage: "arrow.clockwise") {
                        retryLocalRecognitionInstall()
                    }
                    cancelDownloadButton {
                        localRecognitionDownload.acknowledge()
                        HuggingFaceModelImporter.discardPartialDownload(of: metadata, modelsDirectory: localASRModelStoreURL)
                    }
                }
            case .cancelling, .idle, .finished:
                ProgressView().controlSize(.small)
            }
        } label: {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(metadata.modelInfo.displayName)
                Text("\(localizer.t(L.Models.noteCustomLink)) · \(formattedModelSize(metadata.sizeBytes))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func cancelDownloadButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(localizer.t(L.Models.cancelDownload))
        .help(localizer.t(L.Models.cancelDownload))
    }

    private func customRecognitionModelRows(_ snapshot: RecognitionModelList.Snapshot) -> [RecognitionModelRow] {
        // An added model whose file has gone is left out; adding the file again brings it back.
        RecognitionModelRow.customRows(
            entries: snapshot.entries.filter(\.isInstalled),
            custom: snapshot.custom,
            t: { localizer.t($0) },
            formatSize: formattedModelSize
        )
    }

    private func chooseRecognitionModelFile() {
        #if canImport(AppKit)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "bin") ?? .data]
        panel.prompt = addRecognitionModelTitle
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                importRecognitionModelFile(url)
            }
        }
        #endif
    }

    /// 读文件头、算校验和、复制都在后台；完成后像下载完一样切到这个模型。
    func importRecognitionModelFile(_ url: URL) {
        guard !modelImportInProgress else { return }
        modelImportInProgress = true
        recognitionModelProblem = nil
        let directory = localASRModelStoreURL
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try CustomASRModelImporter.importFile(at: url, modelsDirectory: directory) }
            }.value
            modelImportInProgress = false
            switch result {
            case .success(let record):
                let installedPath = directory
                    .appendingPathComponent(ASRModelLibrary.customFolderName, isDirectory: true)
                    .appendingPathComponent(record.fileName, isDirectory: false)
                draft = RecognitionModelChoice.settings(
                    draft,
                    afterModelListDownload: .init(modelID: record.id, installedPath: installedPath.path)
                )
                localASRModelCatalogVersion += 1
                storageSizes["asrModels"] = nil
            case .failure(let error):
                recognitionModelProblem = localizer.t(Self.importMessageKey(for: error))
            }
        }
    }

    nonisolated static func importMessageKey(for error: Error) -> String {
        switch error as? CustomASRModelError {
        case .notAModel?, .tooSmall?, .tooLarge?:
            return L.Models.importNotModel
        case .insufficientSpace?:
            return L.Models.importNoSpace
        case .unreadable?, .copyFailed?, nil:
            return L.Models.importFailed
        }
    }

    // MARK: 模型列表

    /// 每个模型一行：名称，下面是语言、速度、准确度和大小的记号；行尾是这一刻能做的那一件事。
    private var recognitionModelListSection: some View {
        Section {
            if let snapshot = recognitionModels.snapshot {
                ForEach(builtInRecognitionModelRows(snapshot)) { row in
                    recognitionModelRow(row)
                }
                if let name = unlistedCurrentModelName(snapshot) {
                    LabeledContent(localizer.t(L.Models.currentOther, name)) {
                        recognitionModelInUseLabel
                    }
                }
                addRecognitionModelRow
                if let recognitionModelProblem {
                    SettingsStatusLabel(text: recognitionModelProblem, tone: .warning)
                }
            } else {
                HStack {
                    Spacer(minLength: 0)
                    ProgressView().controlSize(.small)
                    Spacer(minLength: 0)
                }
            }
        } header: {
            Text(localizer.t(L.Models.sectionTitle))
        } footer: {
            // 已下载的模型一共多大，在「存储与组件」里说，这里不重复。
            Text(localizer.t(L.Models.footer))
        }
        .task { reviewedModels = await ReviewedModelCatalog.shared.available() }
        .task(id: localASRModelCatalogVersion) {
            recognitionModels.reload(directoryURL: localASRModelStoreURL)
        }
        .confirmationDialog(
            localizer.t(L.Models.deleteConfirmTitle, pendingModelDeletion?.name ?? ""),
            isPresented: pendingModelDeletionBinding,
            presenting: pendingModelDeletion
        ) { row in
            Button(localizer.t(L.Models.delete), role: .destructive) {
                deleteLocalRecognitionModel(row)
            }
            Button(localizer.t(L.Common.cancel), role: .cancel) {}
        } message: { row in
            Text(localizer.t(
                row.isCustom ? L.Models.deleteConfirmCustom : L.Models.deleteConfirmBuiltIn,
                formattedModelSize(row.entry.sizeBytes)
            ))
        }
    }

    private func recognitionModelRow(_ row: RecognitionModelRow) -> some View {
        LabeledContent {
            HStack(spacing: Spacing.md) {
                recognitionModelControl(row)
                if row.entry.isInstalled {
                    Menu {
                        recognitionModelActions(row)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .accessibilityLabel(localizer.t(L.Models.moreActions))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(localizer.t(L.Models.moreActions))
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(row.name)
                recognitionModelSummary(row)
            }
        }
        .contextMenu {
            if row.entry.isInstalled {
                recognitionModelActions(row)
            }
        }
    }

    /// 内置模型用记号（地球或 EN、闪电、圆点、大小，推荐的带星）；自己添加的模型说它从哪来。
    /// 放不下（空间不够）或这台 Mac 内存偏小时，整行是橙色三角加文字：颜色只上图标。
    @ViewBuilder
    private func recognitionModelSummary(_ row: RecognitionModelRow) -> some View {
        if !row.entry.isInstalled, row.entry.installState == .insufficientDiskSpace,
           localRecognitionDownload.modelID != row.id {
            SettingsWarningLine(text: localizer.t(
                L.Models.needsSpace,
                formattedModelSize(recognitionModels.snapshot?.requiredFreeBytes[row.id] ?? row.entry.status.sizeBytes)
            ))
        } else if row.isMemoryTight {
            SettingsWarningLine(text: row.summary)
        } else if let speed = row.speed, let accuracy = row.accuracy {
            let recommended: String = localizer.t(L.Models.recommended)
            RecognitionModelTraitsLine(
                isEnglishOnly: row.isEnglishOnly,
                languageName: localizer.t(row.isEnglishOnly ? L.Models.languageEnglish : L.Models.languageMultilingual),
                speed: speed,
                accuracy: accuracy,
                sizeText: row.sizeText,
                isRecommended: row.isRecommended,
                speedName: localizer.t(L.Models.speedRating),
                accuracyName: localizer.t(L.Models.accuracyRating),
                recommendedName: recommended,
                accessibilityText: row.isRecommended ? row.summary + " · " + recommended : row.summary
            )
        } else {
            Text(row.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func recognitionModelActions(_ row: RecognitionModelRow) -> some View {
        let inUse = recognitionModelIsUsedByATask(row)
        Button(localizer.t(L.Models.deleteEllipsis), role: .destructive) {
            pendingModelDeletion = row
        }
        .disabled(inUse)
        if inUse {
            // A menu shows no tooltip: why Delete is dimmed is a line of its own.
            Text(localizer.t(L.Models.inUseByTask))
        }
    }

    /// 行尾控件，按状态取一种，都是图标（悬停和读屏是原来的文字）：正在使用（实心勾）/
    /// 使用（空心圈，像单选）/ 进度和取消 / 重试 / 空间不足 / 下载。
    @ViewBuilder
    private func recognitionModelControl(_ row: RecognitionModelRow) -> some View {
        let download = localRecognitionDownload
        let isThisDownload = download.modelID == row.id
        if row.entry.isInstalled {
            if isCurrentRecognitionModel(row) {
                recognitionModelInUseLabel
            } else {
                recognitionModelIconButton(L.Models.use, systemImage: "circle") {
                    useLocalASRModel(row.entry)
                }
            }
        } else if isThisDownload, case .downloading(let fraction) = download.phase {
            HStack(spacing: Spacing.sm) {
                ProgressView(value: fraction ?? 0)
                    .frame(width: Layout.settingsProgressWidth)
                cancelDownloadButton { cancelLocalRecognitionInstall() }
            }
        } else if isThisDownload, download.phase == .cancelling {
            ProgressView().controlSize(.small)
        } else if isThisDownload, download.phase == .failed {
            recognitionModelIconButton(L.Common.retry, systemImage: "arrow.clockwise") {
                retryLocalRecognitionInstall()
            }
        } else if row.entry.installState == .insufficientDiskSpace {
            // 腾出空间后，窗口回到前面时会自动重查（SettingsView 的 appearsActive）。
            recognitionModelIconButton(L.Models.download, systemImage: "arrow.down.circle") {}
                .disabled(true)
        } else if let remaining = recognitionModels.snapshot?.remainingBytesToResume[row.id] {
            // An earlier download stopped half way (a quit, a dropped connection): this one
            // continues from there.
            recognitionModelIconButton(
                title: localizer.t(L.Models.resumeDownload, formattedModelSize(remaining)),
                systemImage: "arrow.down.circle.dotted"
            ) {
                installLocalRecognitionModel(id: row.id, origin: .modelList)
            }
            .disabled(download.isRunning)
        } else {
            recognitionModelIconButton(L.Models.download, systemImage: "arrow.down.circle") {
                installLocalRecognitionModel(id: row.id, origin: .modelList)
            }
            .disabled(download.isRunning)
        }
    }

    private var recognitionModelInUseLabel: some View {
        Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(.tint)
            .imageScale(.large)
            .help(localizer.t(L.Models.inUse))
            .accessibilityLabel(localizer.t(L.Models.inUse))
    }

    /// A row's action as a symbol; its words are the tooltip and what screen readers say.
    private func recognitionModelIconButton(
        _ titleKey: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        recognitionModelIconButton(title: localizer.t(titleKey), systemImage: systemImage, action: action)
    }

    private func recognitionModelIconButton(
        title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .imageScale(.large)
        }
        .buttonStyle(.borderless)
        .help(title)
        .accessibilityLabel(title)
    }

    // MARK: 状态

    private func builtInRecognitionModelRows(_ snapshot: RecognitionModelList.Snapshot) -> [RecognitionModelRow] {
        RecognitionModelRow.builtInRows(
            entries: snapshot.entries,
            recommendedID: RecognitionModelPresentation.recommendedModelID(),
            t: { localizer.t($0) },
            formatSize: formattedModelSize
        )
    }

    func isCurrentRecognitionModel(_ row: RecognitionModelRow) -> Bool {
        draft.localASRModelID == row.id
    }

    /// A model the settings point at that is not in the list (a file chosen by hand in an
    /// earlier version): shown by its file name so the page still says what is in use.
    private func unlistedCurrentModelName(_ snapshot: RecognitionModelList.Snapshot) -> String? {
        let file = draft.localASRModelPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !file.isEmpty, FileManager.default.fileExists(atPath: file) else { return nil }
        let listed = snapshot.entries.contains { $0.isInstalled && $0.installedURL.path == file }
        return listed ? nil : URL(fileURLWithPath: file).lastPathComponent
    }

    func recognitionModelIsUsedByATask(_ row: RecognitionModelRow) -> Bool {
        !ASRModelUsage.tasks(using: row.entry.installedURL.path, in: model.queue.items).isEmpty
    }

    private var pendingModelDeletionBinding: Binding<Bool> {
        Binding(
            get: { pendingModelDeletion != nil },
            set: { if !$0 { pendingModelDeletion = nil } }
        )
    }

    func formattedModelSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: 删除

    /// 删掉的是正在用的模型时，换成剩下的最合适的一个；一个都不剩时本机识别关闭。
    func deleteLocalRecognitionModel(_ row: RecognitionModelRow) {
        pendingModelDeletion = nil
        guard row.entry.isInstalled else { return }
        // A task may have started with this model while the confirmation was open.
        guard !recognitionModelIsUsedByATask(row) else {
            recognitionModelProblem = localizer.t(L.Models.inUseByTask)
            return
        }
        recognitionModelProblem = nil
        let library = ASRModelLibrary.withAddedModels(directoryURL: localASRModelStoreURL)
        do {
            try library.delete(id: row.id)
        } catch {
            recognitionModelProblem = localizer.t(L.Models.deleteFailed)
            return
        }
        let snapshot = recognitionModels.snapshot
        let replacement = RecognitionModelChoice.replacement(
            afterDeleting: row.id,
            installed: snapshot?.entries ?? [],
            custom: snapshot?.custom ?? [],
            recommendedID: RecognitionModelPresentation.recommendedModelID()
        )
        let updated = RecognitionModelChoice.settings(draft, afterDeleting: row.id, replacement: replacement)
        if updated != draft {
            draft = updated
            _ = commitDraftImmediately()
        }
        localASRModelCatalogVersion += 1
        storageSizes["asrModels"] = nil
    }

    // MARK: 云端识别（默认关闭，需要明确同意）

    /// 云端识别会上传音频并可能产生费用：只有一个开关，打开时先弹确认框，
    /// 确认后才同时写入「允许」和「同意」，服务地址和密钥也才出现。关掉只关「允许」。
    var cloudRecognitionServiceSection: some View {
        Section {
            Toggle(isOn: cloudRecognitionBinding) {
                Label(localizer.t(L.Settings.cloudASREnabled), systemImage: "icloud")
            }
                .confirmationDialog(
                    localizer.t(L.Settings.cloudASRConfirmTitle),
                    isPresented: $showCloudRecognitionConfirm
                ) {
                    Button(localizer.t(L.Settings.cloudASRConfirmAction)) {
                        draft.setCloudRecognitionEnabled(true)
                    }
                    Button(localizer.t(L.Common.cancel), role: .cancel) {}
                } message: {
                    Text(localizer.t(L.Settings.cloudASRConfirmMessage))
                }
            if draft.cloudRecognitionEnabled {
                cloudRecognitionServiceFields
            }
            if showsCloudRecognitionSetupHint, !draft.isCloudASRConfigured {
                SettingsStatusLabel(text: localizer.t(L.Settings.cloudASRSetupHint), tone: .warning)
            }
        } header: {
            Text(localizer.t(L.Settings.cloudASRSection))
        } footer: {
            // 关着时开关名已经说清楚；打开后才说上传和费用。
            if draft.cloudRecognitionEnabled {
                Text(localizer.t(L.Settings.cloudASRFooterEnabled))
            }
        }
    }

    private var cloudRecognitionBinding: Binding<Bool> {
        Binding(
            get: { draft.cloudRecognitionEnabled },
            set: { isOn in
                if isOn {
                    // 先问清楚：确认框里点「打开」才真的打开。
                    showCloudRecognitionConfirm = true
                } else {
                    draft.setCloudRecognitionEnabled(false)
                }
            }
        )
    }

    @ViewBuilder
    private var cloudRecognitionServiceFields: some View {
        TextField(localizer.t(L.Settings.serviceURL), text: $draft.cloudASRBaseURL)
            .autocorrectionDisabled()
        TextField(localizer.t(L.Settings.cloudASRModel), text: $draft.cloudASRModel)
            .autocorrectionDisabled()
        LabeledContent(localizer.t(L.Settings.apiKey)) {
            HStack(spacing: Spacing.md) {
                SecureField(localizer.t(L.Settings.apiKey), text: $draft.cloudASRAuthToken)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 160)
                    .focused($cloudASRAuthTokenFocused)
                    .onSubmit { _ = commitDraftImmediately() }
                if draft.cloudASRAuthToken != model.settings.cloudASRAuthToken {
                    Button(localizer.t(L.Settings.saveKey)) {
                        _ = commitDraftImmediately()
                    }
                } else if !draft.cloudASRAuthToken.isEmpty {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityLabel(localizer.t(L.Settings.keySaved))
                }
            }
        }
        .onChange(of: cloudASRAuthTokenFocused) { wasFocused, isFocused in
            guard wasFocused, !isFocused else { return }
            _ = commitDraftImmediately()
        }
        if pendingCloudRecognitionTaskID != nil {
            LabeledContent(localizer.t(L.Settings.localRecognitionCloudTaskHint)) {
                Button(localizer.t(L.Settings.localRecognitionSaveCloudTask)) {
                    saveCloudRecognitionForPendingTask()
                }
            }
        }
    }

    private func saveCloudRecognitionForPendingTask() {
        guard commitDraftImmediately(), let queueID = pendingCloudRecognitionTaskID else { return }
        guard model.refreshQueuedCloudRecognitionCapability(id: queueID) else { return }
        // 按钮消失就是回答；成功不再另弹一条提示。
        pendingCloudRecognitionTaskID = nil
    }
}

// MARK: - 从 Hugging Face 链接添加

/// The link sheet: paste, check (size and checksum only), confirm, then download.
struct RecognitionModelLinkImport: Equatable {
    enum Phase: Equatable {
        case editing
        case checking
        case confirming(HuggingFaceModelMetadata)
        /// A localization key.
        case failed(String)
    }

    var text = ""
    var phase: Phase = .editing
}

struct RecognitionModelLinkSheet: View {
    @EnvironmentObject private var localizer: Localizer
    @Binding var state: RecognitionModelLinkImport
    let requiredSpace: (HuggingFaceModelMetadata) -> String
    let downloadIsBusy: Bool
    let check: (String) -> Void
    let download: (HuggingFaceModelMetadata) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            Text(localizer.t(L.Models.linkTitle))
                .font(.headline)
            if case .confirming(let metadata) = state.phase {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(metadata.modelInfo.displayName)
                        .fontWeight(.medium)
                    Text(localizer.t(
                        L.Models.linkConfirm,
                        ByteCountFormatter.string(fromByteCount: metadata.sizeBytes, countStyle: .file),
                        requiredSpace(metadata)
                    ))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                TextField(localizer.t(L.Models.linkField), text: textBinding, prompt: Text("https://huggingface.co/…"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .disabled(state.phase == .checking)
                    .onSubmit(proceed)
                statusLine
            }
            HStack {
                Spacer(minLength: 0)
                Button(localizer.t(L.Common.cancel), action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(primaryTitle, action: proceed)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canProceed)
            }
        }
        .padding(Spacing.xl)
        .frame(width: 440)
    }

    @ViewBuilder
    private var statusLine: some View {
        switch state.phase {
        case .checking:
            HStack(spacing: Spacing.sm) {
                ProgressView().controlSize(.small)
                Text(localizer.t(L.Models.linkChecking))
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        case .failed(let key):
            Text(localizer.t(key))
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        case .editing, .confirming:
            Text(localizer.t(L.Models.linkHint))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var textBinding: Binding<String> {
        Binding(
            get: { state.text },
            set: {
                state.text = $0
                if case .failed = state.phase { state.phase = .editing }
            }
        )
    }

    private var primaryTitle: String {
        if case .confirming = state.phase { return localizer.t(L.Models.download) }
        return localizer.t(L.Models.linkContinue)
    }

    private var canProceed: Bool {
        switch state.phase {
        case .confirming: return !downloadIsBusy
        case .checking: return false
        case .editing, .failed: return !state.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func proceed() {
        guard canProceed else { return }
        if case .confirming(let metadata) = state.phase {
            download(metadata)
        } else {
            check(state.text)
        }
    }
}
