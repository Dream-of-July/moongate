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
    }

    @Published private(set) var snapshot: Snapshot?
    private var generation = 0

    func reload(directoryURL: URL) {
        generation += 1
        let generation = generation
        Task { [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                let library = ASRModelLibrary.withAddedModels(directoryURL: directoryURL)
                return Snapshot(
                    entries: library.entries(),
                    custom: library.custom,
                    installedBytes: library.installedBytes()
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
                }
                .fixedSize()
                .disabled(modelImportInProgress)
            }
        } header: {
            Text(localizer.t(L.Models.customSection))
        } footer: {
            Text(localizer.t(L.Models.customFooter))
        }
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

    static func importMessageKey(for error: Error) -> String {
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
        .help(inUse ? localizer.t(L.Models.inUseByTask) : "")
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
                Button {
                    cancelLocalRecognitionInstall()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(localizer.t(L.Models.cancelDownload))
                .help(localizer.t(L.Models.cancelDownload))
            }
        } else if isThisDownload, download.phase == .cancelling {
            ProgressView().controlSize(.small)
        } else if isThisDownload, download.phase == .failed {
            Button(localizer.t(L.Common.retry)) {
                retryLocalRecognitionInstall()
            }
        } else if row.entry.installState == .insufficientDiskSpace {
            Button(localizer.t(L.Models.needsSpace, formattedModelSize(row.entry.status.sizeBytes))) {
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
        guard row.entry.isInstalled, !recognitionModelIsUsedByATask(row) else { return }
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
