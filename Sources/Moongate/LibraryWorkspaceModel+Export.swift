import AppKit
import Foundation
import MoongateCore
import UniformTypeIdentifiers

/// M3b: exports, the file list and local videos. The rules live in
/// `ItemExportOptions`, `BurnedExportPlan`, `LibraryFileList` and
/// `LocalVideoImport`; this only connects them to the library, the queue
/// and the system panels.
extension LibraryWorkspaceModel {
    // MARK: Export

    func exportJob(for itemID: UUID) -> QueueManager.ExportJob? {
        exportJobs.first { $0.libraryItemID == itemID }
    }

    /// Nil for a video that is gone.
    func exportOptions(for itemID: UUID) -> ItemExportOptions? {
        guard let item = libraryItem(id: itemID) else { return nil }
        return ItemExportOptions.evaluate(
            version: item.latestVersion,
            isBusy: processing(for: itemID)?.state.isActive == true,
            isExporting: exportJob(for: itemID) != nil,
            isRetimingSubtitles: retimingSubtitleItemIDs.contains(itemID),
            resolve: absoluteURL(for:)
        )
    }

    /// Asks where to save, in which format and with which text, then writes
    /// the subtitle file. The panel itself asks before replacing a file.
    func exportSubtitleFile(itemID: UUID) {
        // A subtitle being put back on the video's clock would be saved with its old times.
        guard !retimingSubtitleItemIDs.contains(itemID) else {
            showToast(CoreL10n.t(L.Export.busy), style: .warning)
            return
        }
        Task { [weak self] in
            await self?.repairSubtitleClockBeforeReuse(itemID: itemID)
            self?.presentSubtitleExport(itemID: itemID)
        }
    }

    private func presentSubtitleExport(itemID: UUID) {
        guard let item = libraryItem(id: itemID),
              let version = item.latestVersion,
              let loaded = SubtitleRevisionFiles.load(for: version, resolve: absoluteURL(for:)),
              !loaded.document.cues.isEmpty else {
            showToast(CoreL10n.t(L.Export.subtitleEmpty), style: .warning)
            return
        }
        let document = loaded.document
        let glossed = SubtitleFileExport.glossed(document, version: version, resolve: absoluteURL(for:))
        SubtitleExportPanel.present(
            title: item.title,
            contents: SubtitleFileExport.contents(for: document),
            offersGlosses: glossed != nil
        ) { [weak self] url, format, content, withGlosses in
            guard let self else { return }
            do {
                try SubtitleFileExport.write(
                    document, glossed: withGlosses ? glossed : nil, format: format, content: content, to: url
                )
                self.showToast(CoreL10n.t(L.Export.subtitleSaved))
            } catch SubtitleFileExport.WriteError.empty {
                self.showToast(CoreL10n.t(L.Export.subtitleEmpty), style: .warning)
            } catch {
                // The system's wording goes to the log, not on screen.
                DiagnosticLog.shared.error("subtitle export failed: \(error.localizedDescription)", category: "export")
                self.showToast(CoreL10n.t(L.Export.subtitleWriteFailed), style: .warning)
            }
        }
    }

    /// Makes (or makes again) a video with the subtitles burned in from the
    /// clean original of the current version, through a burn slot.
    func exportBurnedVideo(itemID: UUID) {
        guard libraryItem(id: itemID) != nil, exportJob(for: itemID) == nil else { return }
        guard !retimingSubtitleItemIDs.contains(itemID) else {
            showToast(CoreL10n.t(L.Export.busy), style: .warning)
            return
        }
        // Subtitles on whisper's shortened clock are put right before they are burned.
        Task { [weak self] in
            await self?.repairSubtitleClockBeforeReuse(itemID: itemID)
            self?.startBurnedExport(itemID: itemID)
        }
    }

    private func startBurnedExport(itemID: UUID) {
        guard let item = libraryItem(id: itemID), exportJob(for: itemID) == nil else { return }
        // A subtitle being put back on the video's clock would be burned with its old times.
        guard processing(for: itemID)?.state.isActive != true, !retimingSubtitleItemIDs.contains(itemID) else {
            // Says the action that waits: exporting, not cleaning up.
            showToast(CoreL10n.t(L.Export.busy), style: .warning)
            return
        }
        guard !isUnsaved(itemID), libraryAcceptsChanges() else { return }
        switch BurnedExportPlan.make(item: item, root: ViewModel.appDownloadsDirectory) {
        case .failure(let refusal):
            showToast(BurnedExportPlan.message(for: refusal), style: .warning)
        case .success(let plan):
            appModel.queue.startExport(
                libraryItemID: itemID,
                libraryVersionID: plan.versionID,
                video: plan.video,
                subtitle: plan.subtitle,
                subtitleText: plan.subtitleText,
                overlay: plan.overlay,
                settings: appModel.settings
            ) { [weak self] result in
                self?.finishExport(result, itemID: itemID, versionID: plan.versionID)
            }
        }
    }

    private func finishExport(_ result: Result<URL, Error>, itemID: UUID, versionID: UUID) {
        let output: URL
        switch result {
        case .failure(MoongateError.cancelled):
            // The person stopped it; nothing to tell them.
            return
        case .failure(let error):
            DiagnosticLog.shared.error("burned export failed: \(error.localizedDescription)", category: "export")
            showToast(CoreL10n.t(L.Export.burnFailed), style: .warning)
            return
        case .success(let url):
            output = url
        }
        let root = ViewModel.appDownloadsDirectory
        Task { [weak self] in
            guard let self else { return }
            do {
                var replaced: [URL] = []
                if let item = self.libraryItem(id: itemID),
                   let planned = try BurnedExportPlan.record(output: output, in: item, versionID: versionID, root: root) {
                    replaced = planned.replaced
                }
                _ = try await self.store.mutate { library in
                    guard let index = library.items.firstIndex(where: { $0.id == itemID }),
                          let recorded = try BurnedExportPlan.record(
                              output: output, in: library.items[index], versionID: versionID, root: root
                          ) else {
                        throw BurnedExportPlan.Refusal.unavailable
                    }
                    library.items[index] = recorded.item
                }
                // The new one is recorded; the earlier export can go.
                for url in replaced where url.standardizedFileURL != output.standardizedFileURL {
                    _ = try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
                }
                // Recorded: a failed re-read must not throw the new file away.
                try? await self.reloadLibrary()
                self.showToast(CoreL10n.t(L.Export.burnDone))
            } catch {
                // The video went away meanwhile: a file the library does not
                // list would only take space.
                _ = try? FileManager.default.trashItem(at: output, resultingItemURL: nil)
                DiagnosticLog.shared.error("burned export could not be recorded: \(error.localizedDescription)", category: "export")
                self.showToast(CoreL10n.t(L.Export.burnFailed), style: .warning)
            }
        }
    }

    func revealBurnedVideo(itemID: UUID) {
        guard let url = exportOptions(for: itemID)?.burnedVideo else {
            showToast(CoreL10n.t(L.Library.revealFileUnavailable), style: .warning)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: File list

    func fileList(for itemID: UUID) -> LibraryFileList? {
        guard let item = libraryItem(id: itemID) else { return nil }
        let busy = processing(for: itemID)?.state.isActive == true || exportJob(for: itemID) != nil
        return LibraryFileList.make(item: item, isBusy: busy, exists: { [weak self] artifact in
            guard let url = self?.absoluteURL(for: artifact) else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }) { [weak self] artifact in
            if let size = artifact.size { return size }
            guard let url = self?.absoluteURL(for: artifact),
                  let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
            return Int64(size)
        }
    }

    /// Moves an export, or the files of an older version, to the Trash and
    /// drops them from the record. Called after the inspector's confirmation.
    func removeFiles(_ removal: LibraryFileList.Removal, itemID: UUID) {
        guard let item = libraryItem(id: itemID) else { return }
        guard processing(for: itemID)?.state.isActive != true, exportJob(for: itemID) == nil else {
            showToast(CoreL10n.t(L.Files.busy), style: .warning)
            return
        }
        guard !isUnsaved(itemID), libraryAcceptsChanges() else { return }
        let root = ViewModel.appDownloadsDirectory
        guard let plan = LibraryFileList.plan(removal, in: item, root: root) else { return }
        do {
            for url in plan.files where FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
        } catch {
            showToast(CoreL10n.t(L.Files.moveFailed), style: .warning)
            return
        }
        if case .version(let versionID) = removal {
            suppressedQueueVersionIDs.insert(versionID)
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.store.mutate { library in
                    guard let index = library.items.firstIndex(where: { $0.id == itemID }),
                          let updated = LibraryFileList.plan(removal, in: library.items[index], root: root) else {
                        return
                    }
                    library.items[index] = updated.item
                }
                // The file list shows the result; no message on top.
                try await self.reloadLibrary()
            } catch {
                self.libraryOperationFailed(error)
            }
        }
    }

    // MARK: Local videos

    /// Imports chosen video files after the add popover's choice.
    /// `configuration == nil`: the video only.
    func importVideos(_ videos: [URL], configuration: QueuedProcessingConfiguration?) {
        guard !videos.isEmpty, libraryAcceptsChanges() else { return }
        // Imports go where new downloads go; the item remembers that folder.
        let saveLocation = appModel.downloadsFolderForNewWork()
        let root = saveLocation.folder
        let rootPath = DownloadsFolder.storedPath(for: root)
        let settings = appModel.settings
        Task { [weak self] in
            guard let self else { return }
            let outcome = await LocalVideoImport.run(
                videos,
                root: root,
                rootPath: rootPath,
                configuration: configuration,
                settings: settings,
                store: self.store,
                queue: self.appModel.queue
            )
            try? await self.reloadLibrary()
            let usedFallbackLocation = saveLocation.notice != nil
            if !outcome.failed.isEmpty {
                let reasons = Set(outcome.failed.map { $0.reason.rawValue }).sorted().joined(separator: ", ")
                DiagnosticLog.shared.error("local import: \(outcome.failed.count) failed (\(reasons))", category: "import")
                self.presentImportReceipt(MacImportReceipt(
                    importedCount: outcome.imported.count,
                    failures: outcome.failed,
                    usedFallbackLocation: usedFallbackLocation
                ))
            } else if usedFallbackLocation, !outcome.imported.isEmpty {
                self.showToast(
                    MacImportReceipt.savedUsingFallback(count: outcome.imported.count, language: CoreL10n.language),
                    style: .warning
                )
            } else if outcome.imported.count == 1, let id = outcome.imported.first {
                self.showToast(CoreL10n.t(L.Import.imported, self.libraryItem(id: id)?.title ?? ""))
            } else if outcome.imported.count > 1 {
                self.showToast(CoreL10n.t(L.Import.importedCount, outcome.imported.count))
            }
            if Self.selectsImportedVideo(importedCount: outcome.imported.count, page: self.page) {
                self.selectedItemID = outcome.imported.first
            }
        }
    }

    /// One imported video is selected in the library. A video's page or the
    /// player stays on what it shows: selecting would close it, and the
    /// toast already says the video was imported.
    static func selectsImportedVideo(importedCount: Int, page: BrowsePage) -> Bool {
        importedCount == 1 && page == .library
    }

    /// One line for files that are not videos.
    func rejectNonVideos(_ rejected: [URL]) {
        guard !rejected.isEmpty else { return }
        if rejected.count == 1, let only = rejected.first {
            showToast(CoreL10n.t(L.Import.rejectedOne, only.lastPathComponent), style: .warning)
        } else {
            showToast(CoreL10n.t(L.Import.rejectedSeveral, rejected.count), style: .warning)
        }
    }

    /// How imported videos would get subtitles now: on this Mac first, else
    /// in the cloud. Nil when neither is ready.
    var importRecognition: SubtitleSourceKind? {
        if appModel.localASRReadyForDownload { return .localASR }
        if appModel.queue.hasCloudASRGenerator { return .cloudASR }
        return nil
    }
}

// MARK: - Save panel

/// The system save panel with Format and Content choices. Only the contents
/// the document has are offered, and with only one there is no Content row;
/// changing the format changes the extension. "With term glosses" (off until
/// ticked) is there only when the video has glosses, and can be chosen when the
/// content has translations.
@MainActor
enum SubtitleExportPanel {
    static func present(
        title: String,
        contents: [SubtitleExport.Content],
        offersGlosses: Bool = false,
        completion: @escaping (URL, SubtitleExport.Format, SubtitleExport.Content, _ withGlosses: Bool) -> Void
    ) {
        let panel = NSSavePanel()
        panel.title = CoreL10n.t(L.Export.subtitleFile).trimmingCharacters(in: CharacterSet(charactersIn: "…."))
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let controller = AccessoryController(
            panel: panel, title: title, contents: contents, offersGlosses: offersGlosses
        )
        panel.accessoryView = controller.view
        controller.apply()
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            withExtendedLifetime(controller) {}
            guard response == .OK, let url = panel.url else { return }
            completion(url, controller.format, controller.content, controller.withGlosses)
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    enum Row: Equatable { case format, content, glosses }

    /// The rows the panel shows. A menu with one item, or a checkbox for
    /// glosses the video does not have, would only be grey.
    nonisolated static func rows(contentCount: Int, offersGlosses: Bool) -> [Row] {
        [.format] + (contentCount > 1 ? [.content] : []) + (offersGlosses ? [.glosses] : [])
    }

    /// Glosses go with translations only: when no content carries them the
    /// checkbox would stay grey, so it is not there.
    nonisolated static func showsGlosses(_ videoHasGlosses: Bool, contents: [SubtitleExport.Content]) -> Bool {
        videoHasGlosses && contents.contains(where: SubtitleFileExport.carriesGlosses)
    }

    @MainActor
    private final class AccessoryController: NSObject {
        let view: NSView
        private let panel: NSSavePanel
        private let title: String
        private let formats = SubtitleExport.Format.allCases
        private let contents: [SubtitleExport.Content]
        private let formatPopUp = NSPopUpButton()
        private let contentPopUp = NSPopUpButton()
        private let glossCheckbox = NSButton(
            checkboxWithTitle: CoreL10n.t(L.Export.withGlosses), target: nil, action: nil
        )
        private let offersGlosses: Bool

        var format: SubtitleExport.Format { formats[max(formatPopUp.indexOfSelectedItem, 0)] }
        var content: SubtitleExport.Content { contents[max(contentPopUp.indexOfSelectedItem, 0)] }
        var withGlosses: Bool { glossCheckbox.isEnabled && glossCheckbox.state == .on }

        init(panel: NSSavePanel, title: String, contents: [SubtitleExport.Content], offersGlosses: Bool) {
            self.panel = panel
            self.title = title
            self.contents = contents
            self.offersGlosses = SubtitleExportPanel.showsGlosses(offersGlosses, contents: contents)
            glossCheckbox.state = .off
            formatPopUp.addItems(withTitles: formats.map { $0.rawValue.uppercased() })
            contentPopUp.addItems(withTitles: contents.map(Self.label(for:)))
            let (format, content, glosses) = (formatPopUp, contentPopUp, glossCheckbox)
            let rows = SubtitleExportPanel.rows(contentCount: contents.count, offersGlosses: self.offersGlosses)
            let grid = NSGridView(views: rows.map { row -> [NSView] in
                switch row {
                case .format: [NSTextField(labelWithString: CoreL10n.t(L.Export.format)), format]
                case .content: [NSTextField(labelWithString: CoreL10n.t(L.Export.content)), content]
                case .glosses: [NSGridCell.emptyContentView, glosses]
                }
            })
            grid.column(at: 0).xPlacement = .trailing
            grid.rowSpacing = Spacing.md
            grid.columnSpacing = Spacing.md
            let container = NSView()
            grid.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(grid)
            NSLayoutConstraint.activate([
                grid.topAnchor.constraint(equalTo: container.topAnchor, constant: Spacing.lg),
                grid.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -Spacing.lg),
                grid.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                grid.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: Spacing.xxl),
            ])
            view = container
            super.init()
            formatPopUp.target = self
            formatPopUp.action = #selector(formatChanged)
            contentPopUp.target = self
            contentPopUp.action = #selector(contentChanged)
            updateGlossChoice()
        }

        /// Glosses sit in the translation, so the original alone has none.
        private func updateGlossChoice() {
            glossCheckbox.isEnabled = offersGlosses && SubtitleFileExport.carriesGlosses(content)
        }

        @objc private func contentChanged() { updateGlossChoice() }

        /// False until the title has been put in the name field; a fresh
        /// panel starts with "Untitled", so the field cannot tell.
        private var hasNamed = false

        func apply() {
            panel.allowedContentTypes = [Self.contentType(for: format)]
            panel.nameFieldStringValue = SubtitleFileExport.panelFileName(
                edited: hasNamed ? panel.nameFieldStringValue : nil, title: title, format: format
            )
            hasNamed = true
        }

        @objc private func formatChanged() { apply() }

        private static func contentType(for format: SubtitleExport.Format) -> UTType {
            switch format {
            case .txt: return .plainText
            case .srt, .vtt: return UTType(filenameExtension: format.fileExtension) ?? .plainText
            }
        }

        private static func label(for content: SubtitleExport.Content) -> String {
            switch content {
            case .original: return CoreL10n.t(L.Subtitles.modeOriginal)
            case .translation: return CoreL10n.t(L.Subtitles.modeTranslation)
            case .bilingual: return CoreL10n.t(L.Subtitles.modeBilingual)
            }
        }
    }
}
