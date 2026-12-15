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
                for entry in entries where entry.installState == .insufficientDiskSpace {
                    required[entry.id] = library.store(for: entry.model).requiredFreeBytes(for: entry.model)
                }
                return Snapshot(
                    entries: entries,
                    custom: library.custom,
                    installedBytes: library.installedBytes(),
                    requiredFreeBytes: required
                )
            }.value
            guard let self, generation == self.generation else { return }
            self.snapshot = snapshot
        }
    }
}

// MARK: - 语音识别

extension SettingsView {
    @ViewBuilder
    var recognitionModelsPane: some View {
        recognitionModelListSection
        customRecognitionModelsSection
    }

    // MARK: 自己添加的模型

    /// 自己添加的模型和内置的一样能用、能删；「添加…」从这台 Mac 上选文件。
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
            HStack(spacing: Spacing.md) {
                Spacer(minLength: 0)
                if modelImportInProgress {
                    ProgressView().controlSize(.small)
                    Text(localizer.t(L.Models.importing))
                        .foregroundStyle(.secondary)
                }
                Menu(localizer.t(L.Models.addMenu)) {
                    Button(localizer.t(L.Models.addFile)) {
                        chooseRecognitionModelFile()
                    }
                    Button(localizer.t(L.Models.addLink)) {
                        modelLinkImport = RecognitionModelLinkImport()
                    }
                    .disabled(localRecognitionDownload.isRunning)
                }
                .fixedSize()
                .disabled(modelImportInProgress)
            }
        } header: {
            Text(localizer.t(L.Models.customSection))
        } footer: {
            Text(localizer.t(L.Models.customFooter))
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
        model.settingsNotice = nil
        let storeURL = localASRModelStoreURL
        let model = model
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
                    await MainActor.run { model.settingsNotice = CoreL10n.t(L.Models.importNotModel) }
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
                        .frame(width: 96)
                    cancelDownloadButton { cancelLocalRecognitionInstall() }
                }
            case .failed:
                HStack(spacing: Spacing.sm) {
                    Button(localizer.t(L.Common.retry)) {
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
        panel.prompt = localizer.t(L.Models.addMenu).replacingOccurrences(of: "…", with: "")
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
        model.settingsNotice = nil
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
                model.settingsNotice = localizer.t(Self.importMessageKey(for: error))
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

    /// 每个模型一行：名称、语言 · 说明 · 大小，行尾是这一刻能做的那一件事。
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
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(localizer.t(L.Models.footer))
                if let bytes = recognitionModels.snapshot?.installedBytes, bytes > 0 {
                    Text(localizer.t(L.Models.totalSize, formattedModelSize(bytes)))
                }
            }
        }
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
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                HStack(spacing: Spacing.sm) {
                    Text(row.name)
                    if row.isRecommended {
                        Text(localizer.t(L.Models.recommended))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.tint)
                            .padding(.horizontal, Spacing.sm)
                            .padding(.vertical, 1)
                            .background(.tint.opacity(0.12), in: Capsule())
                    }
                }
                Text(row.summary)
                    .font(.caption)
                    .foregroundStyle(row.isMemoryTight ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
        }
        .contextMenu {
            if row.entry.isInstalled {
                recognitionModelActions(row)
            }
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

    /// 行尾控件，按状态取一种：正在使用 / 使用 / 进度和取消 / 重试 / 空间不足 / 下载。
    @ViewBuilder
    private func recognitionModelControl(_ row: RecognitionModelRow) -> some View {
        let download = localRecognitionDownload
        let isThisDownload = download.modelID == row.id
        if row.entry.isInstalled {
            if isCurrentRecognitionModel(row) {
                recognitionModelInUseLabel
            } else {
                Button(localizer.t(L.Models.use)) {
                    useLocalASRModel(row.entry)
                }
            }
        } else if isThisDownload, case .downloading(let fraction) = download.phase {
            HStack(spacing: Spacing.sm) {
                ProgressView(value: fraction ?? 0)
                    .frame(width: 96)
                cancelDownloadButton { cancelLocalRecognitionInstall() }
            }
        } else if isThisDownload, download.phase == .cancelling {
            ProgressView().controlSize(.small)
        } else if isThisDownload, download.phase == .failed {
            Button(localizer.t(L.Common.retry)) {
                retryLocalRecognitionInstall()
            }
        } else if row.entry.installState == .insufficientDiskSpace {
            Button(localizer.t(
                L.Models.needsSpace,
                formattedModelSize(recognitionModels.snapshot?.requiredFreeBytes[row.id] ?? row.entry.status.sizeBytes)
            )) {
                localASRModelCatalogVersion += 1
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(localizer.t(L.Models.needsSpaceHelp))
        } else {
            Button(localizer.t(L.Models.download)) {
                installLocalRecognitionModel(id: row.id, origin: .modelList)
            }
            .disabled(download.isRunning)
        }
    }

    private var recognitionModelInUseLabel: some View {
        Label(localizer.t(L.Models.inUse), systemImage: "checkmark")
            .foregroundStyle(.secondary)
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
            model.settingsNotice = localizer.t(L.Models.inUseByTask)
            return
        }
        let library = ASRModelLibrary.withAddedModels(directoryURL: localASRModelStoreURL)
        do {
            try library.delete(id: row.id)
        } catch {
            model.settingsNotice = localizer.t(L.Models.deleteFailed)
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
