import Foundation
import MoongateCore
import UniformTypeIdentifiers

// MARK: - What an item can export

/// What the Export menus offer for one video, worked out from its current
/// version and the files on disk. The item menu, the File menu, the toolbar
/// and the tests all read this, so they agree.
struct ItemExportOptions: Equatable {
    /// The version has subtitles to write out as SRT, VTT or TXT.
    var canExportSubtitleFile = false
    /// A clean original and a subtitle are on disk and nothing else runs (nor
    /// is the subtitle being put back on the video's clock: it would be
    /// burned with its old times).
    var canBurn = false
    /// A video with the subtitles burned in that is already there: the
    /// latest export, else the one the download made.
    var burnedVideo: URL?
    /// A burned video is being made for this item right now.
    var isExporting = false

    static let none = ItemExportOptions()

    /// Anything to show in an Export menu.
    var isEmpty: Bool { !canExportSubtitleFile && !canBurn && burnedVideo == nil && !isExporting }

    static func evaluate(
        version: LibraryVersion?,
        isBusy: Bool,
        isExporting: Bool,
        isRetimingSubtitles: Bool = false,
        resolve: (LibraryArtifact) -> URL?,
        exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> ItemExportOptions {
        guard let version else { return .none }
        var options = ItemExportOptions()
        options.isExporting = isExporting
        let subtitleRoles: Set<LibraryArtifactRole> = [.subtitleDocument, .translatedSubtitle, .sourceSubtitle]
        options.canExportSubtitleFile = version.artifacts.contains {
            subtitleRoles.contains($0.role) && resolve($0).map(exists) == true
        }
        let burned = version.artifacts.filter { $0.role == .export }.reversed()
            + version.artifacts.filter { $0.role == .renderedVideo }
        options.burnedVideo = burned.lazy.compactMap(resolve).first(where: exists)
        let cleanVideo = BurnedExport.cleanVideo(in: version).flatMap(resolve).map(exists) == true
        let subtitle = BurnedExport.subtitle(in: version, resolve: resolve, exists: exists) != nil
        options.canBurn = !isBusy && !isExporting && !isRetimingSubtitles && cleanVideo && subtitle
        return options
    }
}

// MARK: - Subtitle files

/// Writing a subtitle file from a version's subtitle document.
@MainActor
enum SubtitleFileExport {
    /// The contents the document can give: the original always, the
    /// translation and both together only when there is a translation.
    static func contents(for document: SubtitleDocument) -> [SubtitleExport.Content] {
        let translated = document.cues.contains {
            !($0.translation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        return translated ? [.bilingual, .translation, .original] : [.original]
    }

    /// The item's title as a file name, with the format's extension.
    static func defaultFileName(title: String, format: SubtitleExport.Format) -> String {
        let name = ViewModel.sanitizedFolderName(title)
        return (name.isEmpty ? "Subtitles" : name) + "." + format.fileExtension
    }

    /// The save panel's name after a format is chosen. The first time
    /// (`edited == nil`) it is the item's title, whatever the panel started
    /// with ("Untitled"); after that the person's name is kept and only the
    /// extension follows the format.
    static func panelFileName(edited: String?, title: String, format: SubtitleExport.Format) -> String {
        guard let edited, !edited.isEmpty else { return defaultFileName(title: title, format: format) }
        return (edited as NSString).deletingPathExtension + "." + format.fileExtension
    }

    enum WriteError: Error, Equatable {
        /// Nothing to write for this content.
        case empty
    }

    /// The document with its term glosses in the translations, for the
    /// "with glosses" choice of the save panel; nil when the version has none
    /// that can be shown, and the choice is then not offered.
    static func glossed(
        _ document: SubtitleDocument,
        version: LibraryVersion,
        resolve: (LibraryArtifact) -> URL?,
        load: (URL) -> ScreenTextDocument? = ScreenTextDocument.load
    ) -> SubtitleDocument? {
        let screenText = version.artifacts.lazy
            .filter { $0.role == .translatedSubtitle }
            .compactMap(resolve)
            .compactMap { BurnOverlay.screenTextDocument(in: version, subtitle: $0, resolve: resolve, load: load) }
            .first { $0.targetLanguage == nil || document.targetLanguage == nil || $0.targetLanguage == document.targetLanguage }
        return SubtitleExport.glossed(document, screenText: screenText)
    }

    /// Glosses are part of the translation: a file with the original only
    /// has none.
    static func carriesGlosses(_ content: SubtitleExport.Content) -> Bool {
        content != .original
    }

    /// Writes the file atomically. The save panel has already asked before
    /// an existing file is replaced. `glossed` is the document with its
    /// glosses (see `glossed`), written in place of `document` where the
    /// content has translations.
    static func write(
        _ document: SubtitleDocument,
        glossed: SubtitleDocument? = nil,
        format: SubtitleExport.Format,
        content: SubtitleExport.Content,
        to url: URL
    ) throws {
        let source = carriesGlosses(content) ? glossed ?? document : document
        let text = SubtitleExport.render(source, format: format, content: content)
        let hasCues = format == .vtt ? text.contains("-->") : !text.isEmpty
        guard hasCues else { throw WriteError.empty }
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - The file list

/// Every version of a video and its files, with sizes, which version is
/// current, and what may be cleaned up: an export, or all files of an older
/// version. Nothing of the current version but its export can go, so its
/// original video always stays.
struct LibraryFileList: Equatable {
    enum Removal: Equatable, Hashable {
        case export(versionID: UUID, artifactID: UUID)
        case version(UUID)
    }

    struct File: Identifiable, Equatable {
        let id: UUID
        let role: LibraryArtifactRole
        let name: String
        let size: Int64?
        let removal: Removal?
        /// Set only when another file of the version would show the same
        /// title, so the two rows can be told apart. Empty otherwise.
        var qualifier: [QualifierPart] = []

        /// A file a person can use on its own: a video or a subtitle file. The
        /// app's own files (the subtitle document, on-screen text, the cover)
        /// are not listed, but their size still counts in the version's total.
        var isListedInInspector: Bool {
            switch role {
            case .video, .renderedVideo, .export, .sourceSubtitle, .translatedSubtitle: true
            case .subtitleDocument, .screenText, .thumbnail, .other: false
            }
        }
    }

    /// A short word after a file's title, from its name alone.
    enum QualifierPart: Equatable, Hashable {
        /// Downloaded with the video: the site's own or automatic subtitles.
        case platform
        case localRecognition
        case cloudRecognition
        case imported
        /// The file's extension, upper-cased: `VTT`.
        case fileType(String)
    }

    struct Version: Identifiable, Equatable {
        let id: UUID
        let number: Int
        let createdAt: Date
        let isCurrent: Bool
        let files: [File]
        let totalSize: Int64
        let removal: Removal?
    }

    /// The current version first, then older ones, newest first.
    let versions: [Version]
    let totalSize: Int64

    /// Whether taking `versionID` away would leave the item without a video
    /// it has now: its clean original when no other version keeps one on
    /// disk, or its only video of any kind. The newest version can lack a
    /// video (a refresh whose download failed), so "older" alone is not safe.
    static func removalLosesVideo(
        _ versionID: UUID,
        in item: MoongateCore.LibraryItem,
        exists: (LibraryArtifact) -> Bool
    ) -> Bool {
        guard let version = item.versions.first(where: { $0.id == versionID }) else { return false }
        let removed = version.artifacts.filter(exists)
        let remaining = item.versions.filter { $0.id != versionID }.flatMap(\.artifacts).filter(exists)
        let keepsOriginal = remaining.contains { $0.role == .video }
        let keepsAnyVideo = remaining.contains { $0.role == .video || $0.role == .renderedVideo }
        if removed.contains(where: { $0.role == .video }), !keepsOriginal { return true }
        if removed.contains(where: { $0.role == .renderedVideo }), !keepsAnyVideo { return true }
        return false
    }

    /// `isBusy`: a task or an export works on the item, so nothing can go.
    /// `exists`: the artifact's file is on disk.
    static func make(
        item: MoongateCore.LibraryItem,
        isBusy: Bool,
        exists: (LibraryArtifact) -> Bool,
        size: (LibraryArtifact) -> Int64?
    ) -> LibraryFileList {
        let current = item.latestVersion?.id
        let ordered = item.versions.sorted { lhs, rhs in
            if lhs.id == current { return true }
            if rhs.id == current { return false }
            return lhs.number == rhs.number ? lhs.createdAt > rhs.createdAt : lhs.number > rhs.number
        }
        let versions = ordered.map { version -> Version in
            let isCurrent = version.id == current
            let files = version.artifacts.map { artifact in
                File(
                    id: artifact.id,
                    role: artifact.role,
                    name: (artifact.relativePath as NSString).lastPathComponent,
                    size: size(artifact),
                    removal: !isBusy && artifact.role == .export
                        ? .export(versionID: version.id, artifactID: artifact.id) : nil
                )
            }.distinguished()
            return Version(
                id: version.id,
                number: version.number,
                createdAt: version.createdAt,
                isCurrent: isCurrent,
                files: files,
                totalSize: files.reduce(0) { $0 + max($1.size ?? 0, 0) },
                removal: !isBusy && !isCurrent && !version.artifacts.isEmpty
                    && !removalLosesVideo(version.id, in: item, exists: exists) ? .version(version.id) : nil
            )
        }
        return LibraryFileList(versions: versions, totalSize: versions.reduce(0) { $0 + $1.totalSize })
    }

    /// Where a subtitle file came from, by the names the pipeline gives
    /// its own files; anything else was downloaded with the video.
    static func provenance(ofSubtitleNamed name: String) -> QualifierPart {
        let lower = name.lowercased()
        if lower.hasPrefix("imported-subtitle.") { return .imported }
        if lower.contains(".local-asr.") { return .localRecognition }
        if lower.contains(".cloud-asr.") { return .cloudRecognition }
        return .platform
    }

    /// The qualifier for each file of a group that shares one title: where
    /// a subtitle came from, else the file type, else both; the first that
    /// tells every file apart. Empty for each when none does, so no row
    /// gets a word that does not help.
    static func qualifiers(forSameTitled files: [File]) -> [[QualifierPart]] {
        guard files.count > 1 else { return files.map { _ in [] } }
        let fileType = { (file: File) -> [QualifierPart] in
            let ext = (file.name as NSString).pathExtension.uppercased()
            return ext.isEmpty ? [] : [.fileType(ext)]
        }
        let provenance = { (file: File) -> [QualifierPart] in
            file.role == .sourceSubtitle ? [Self.provenance(ofSubtitleNamed: file.name)] : []
        }
        let levels: [(File) -> [QualifierPart]] = [
            provenance,
            fileType,
            { provenance($0) + fileType($0) },
        ]
        for level in levels {
            let parts = files.map(level)
            if !parts.contains(where: \.isEmpty), Set(parts).count == parts.count { return parts }
        }
        return files.map { _ in [] }
    }

    /// What a removal takes: the record without those files, and the files
    /// to move to the Trash. A file another remaining version still lists
    /// stays on disk. Nil for a removal the rules above do not allow.
    /// `exists` defaults to the file being on disk under `root`.
    static func plan(
        _ removal: Removal,
        in item: MoongateCore.LibraryItem,
        root: URL,
        exists: ((LibraryArtifact) -> Bool)? = nil
    ) -> (item: MoongateCore.LibraryItem, files: [URL])? {
        // `root` is the default folder; each version may have its own.
        let url = { (artifact: LibraryArtifact) -> URL? in
            let versionRoot = item.versions.first { $0.artifacts.contains { $0.id == artifact.id } }?
                .root(default: root) ?? root
            return LibraryFileLocation.url(for: artifact, root: versionRoot)
        }
        let exists = exists ?? { artifact in
            url(artifact).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        }
        guard let current = item.latestVersion?.id else { return nil }
        var updated = item
        let removed: [LibraryArtifact]
        switch removal {
        case .export(let versionID, let artifactID):
            guard let index = updated.versions.firstIndex(where: { $0.id == versionID }),
                  let artifact = updated.versions[index].artifacts.first(where: { $0.id == artifactID }),
                  artifact.role == .export else { return nil }
            updated.versions[index].artifacts.removeAll { $0.id == artifactID }
            removed = [artifact]
        case .version(let versionID):
            guard versionID != current,
                  !removalLosesVideo(versionID, in: item, exists: exists),
                  let index = updated.versions.firstIndex(where: { $0.id == versionID }) else { return nil }
            removed = updated.versions[index].artifacts
            updated.versions.remove(at: index)
        }
        // Compared as files on disk: the same relative path in another version's
        // folder is a different file, and one still listed by a kept version stays.
        let kept = Set(updated.versions.flatMap { version in
            version.artifacts.compactMap {
                LibraryFileLocation.url(for: $0, root: version.root(default: root))?.standardizedFileURL.path
            }
        })
        var seen = Set<String>()
        let files = removed
            .compactMap(url)
            .filter { !kept.contains($0.standardizedFileURL.path) && seen.insert($0.standardizedFileURL.path).inserted }
        return (updated, files)
    }
}

// MARK: - Local videos

/// Videos from this Mac, dropped on the window or chosen with File > Import
/// Videos. The person's file is cloned into the library folder, never moved
/// or changed; the clone becomes the item's video.
@MainActor
enum LocalVideoImport {
    /// What File > Import Videos lets you pick: exactly the extensions an
    /// import accepts, so an audio file is never offered and then refused.
    static var openPanelTypes: [UTType] {
        var seen = Set<String>()
        return QueueManager.videoExtensions.sorted()
            .compactMap { UTType(filenameExtension: $0) }
            .filter { seen.insert($0.identifier).inserted }
    }

    static func isVideo(_ url: URL) -> Bool {
        url.isFileURL && QueueManager.videoExtensions.contains(url.pathExtension.lowercased())
    }

    /// Videos to import, and everything else (folders and other files).
    static func partition(
        _ urls: [URL],
        isDirectory: (URL) -> Bool = { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
    ) -> (videos: [URL], rejected: [URL]) {
        var videos: [URL] = []
        var rejected: [URL] = []
        var seen = Set<String>()
        for url in urls where seen.insert(url.standardizedFileURL.path).inserted {
            if isVideo(url), !isDirectory(url) { videos.append(url) } else { rejected.append(url) }
        }
        return (videos, rejected)
    }

    static func title(of video: URL) -> String {
        video.deletingPathExtension().lastPathComponent
    }

    /// The library folder a video goes into: `root/<title>/`.
    static func folder(for video: URL, root: URL) -> URL {
        root.appendingPathComponent(ViewModel.sanitizedFolderName(title(of: video)), isDirectory: true)
    }

    /// Copies `video` into `folder` with `copyItem`, which clones on APFS
    /// (no extra space on the same disk) and copies otherwise, so it may
    /// take a while and runs off the main thread. An existing file of the
    /// same name is never replaced.
    nonisolated static func clone(_ video: URL, into folder: URL, fileManager: FileManager = .default) throws -> URL {
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = UniqueFilename.url(
            in: folder,
            stem: video.deletingPathExtension().lastPathComponent,
            ext: video.pathExtension,
            fileExists: { fileManager.fileExists(atPath: $0) }
        )
        try fileManager.copyItem(at: video, to: destination)
        return destination
    }

    /// The library item for a clone: no source link, the clone as its video.
    /// A video that will be recognized starts queued; the queue's own
    /// updates then fill in the same version.
    static func libraryItem(
        clone: URL,
        root: URL,
        title: String,
        itemID: UUID,
        versionID: UUID,
        configuration: QueuedProcessingConfiguration?,
        rootPath: String? = nil,
        now: Date = Date()
    ) throws -> MoongateCore.LibraryItem {
        guard let relativePath = LibraryArtifactRelinker.managedRelativePath(for: clone, within: root) else {
            throw LibraryArtifactRelinkError.outsideManagedDirectory
        }
        let values = try? clone.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let artifact = try LibraryArtifact(
            role: .video,
            relativePath: relativePath,
            size: values?.fileSize.map(Int64.init),
            modifiedAt: values?.contentModificationDate
        )
        let processing = ProcessingSummary(
            state: configuration == nil ? .completed : .queued,
            stage: configuration == nil ? .complete : .transcribe,
            progress: configuration == nil ? 1 : 0,
            configuration: configuration?.libraryConfiguration
                ?? LibraryProcessingConfiguration(outputFormat: OutputFormat.original.rawValue, subtitleMode: ChineseSubtitleMode.off.rawValue),
            updatedAt: now
        )
        return MoongateCore.LibraryItem(
            id: itemID,
            title: title,
            versions: [LibraryVersion(
                id: versionID, number: 1, processing: processing, artifacts: [artifact], createdAt: now, rootPath: rootPath
            )],
            createdAt: now,
            updatedAt: now
        )
    }

    struct Outcome: Equatable {
        var imported: [UUID] = []
        /// A safe file name and a classified reason for each item not imported.
        var failed: [MacImportReceipt.Failure] = []
    }

    /// Imports `videos` one by one: clone into `root`, record the item, and,
    /// when `configuration` asks for subtitles, start them on the clone.
    /// `configuration == nil`: the video only, nothing runs. The record is
    /// written before the task starts, so the queue's updates find it.
    static func run(
        _ videos: [URL],
        root: URL,
        rootPath: String? = nil,
        configuration: QueuedProcessingConfiguration?,
        settings: AppSettings,
        store: LibraryStore,
        queue: QueueManager
    ) async -> Outcome {
        var outcome = Outcome()
        for (offset, video) in videos.enumerated() {
            let folder = folder(for: video, root: root)
            var clone: URL?
            do {
                let copied = try await Task.detached(priority: .userInitiated) {
                    try LocalVideoImport.clone(video, into: folder)
                }.value
                clone = copied
                let itemID = UUID()
                _ = try await admit(copied, root: root, rootPath: rootPath, title: title(of: video), itemID: itemID,
                                    configuration: configuration, settings: settings, store: store, queue: queue)
                outcome.imported.append(itemID)
            } catch {
                // A clone the library does not list would be a stray copy.
                if let clone { try? FileManager.default.removeItem(at: clone) }
                outcome.failed.append(.init(position: offset + 1, file: video, error: error))
            }
        }
        return outcome
    }

    /// Both local clones and fully received phone videos enter the same
    /// record-before-queue path. Freeze the approved settings for that run.
    static func admit(
        _ video: URL, root: URL, rootPath: String?, title: String, itemID: UUID,
        configuration: QueuedProcessingConfiguration?, settings: AppSettings,
        store: LibraryStore, queue: QueueManager, check: @escaping @Sendable () throws -> Void = {}
    ) async throws -> UUID? {
        let versionID = UUID()
        let item = try libraryItem(clone: video, root: root, title: title, itemID: itemID,
                                   versionID: versionID, configuration: configuration, rootPath: rootPath)
        try await store.mutate { library in
            try check()
            guard !library.items.contains(where: { $0.id == itemID }) else { throw CocoaError(.fileWriteFileExists) }
            library.items.append(item)
        }
        guard let configuration else { return nil }
        do { try check() } catch {
            // Do not leave a queued record for a task that never started.
            try await store.mutate { library in
                library.items.removeAll { $0.id == itemID && $0.latestVersion?.id == versionID }
            }
            throw error
        }
        return startProcessing(clone: video, title: title, itemID: itemID, versionID: versionID,
                               configuration: configuration, settings: settings, queue: queue)
    }

    /// The source a recognized local video gets: the library placeholder,
    /// never a web link, so nothing is downloaded.
    static func placeholderSource(for itemID: UUID) -> String {
        "moongate-library://\(itemID.uuidString)"
    }

    /// Starts recognition (and translation or burning, as chosen) on the
    /// clone through the existing local pipeline: the clone is the task's
    /// starting file and the download is skipped. The task runs as version 1
    /// of the item, so the item keeps one version.
    @discardableResult
    static func startProcessing(
        clone: URL,
        title: String,
        itemID: UUID,
        versionID: UUID,
        configuration: QueuedProcessingConfiguration,
        settings: AppSettings,
        queue: QueueManager
    ) -> UUID {
        let kind: SubtitleSourceKind = configuration.subtitleSourcePolicy == .cloudASR ? .cloudASR : .localASR
        let track = SubtitleChoice(
            languageCode: "auto",
            label: CoreL10n.t(kind == .cloudASR ? L.Download.cloudRecognitionTrack : L.Download.localRecognitionTrack),
            sourceKind: kind,
            provider: kind == .localASR ? "whisper.cpp" : "library",
            variant: "import"
        )
        let source = placeholderSource(for: itemID)
        let request = DownloadRequest(
            url: source,
            videoID: "library-\(itemID.uuidString)",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: track.languageCode,
            sourceLanguageIntent: .automatic,
            subtitleSourcePolicy: kind == .cloudASR ? .cloudASR : .forceLocalASR,
            destinationDirectory: clone.deletingLastPathComponent(),
            preferredTitle: title,
            outputFormat: .original
        )
        let info = VideoInfo(
            sourceURL: source,
            videoID: request.videoID,
            title: title,
            durationText: nil,
            thumbnailURL: nil,
            uploader: nil,
            formats: [FormatChoice(id: "best", label: CoreL10n.t(L.Download.reprocessFormatLabel))],
            subtitles: [track]
        )
        return queue.enqueueReprocess(
            info: info,
            request: request,
            chineseMode: configuration.subtitleMode,
            settings: configuration.applying(to: settings),
            existingFiles: [clone],
            libraryItemID: itemID,
            libraryVersionID: versionID,
            reuseExistingArtifacts: true
        )
    }
}

extension Array where Element == LibraryFileList.File {
    /// The same files, with a qualifier on those whose title another shares.
    /// The title comes from the role (a thumbnail reads as any other file),
    /// so files are grouped by it.
    func distinguished() -> [LibraryFileList.File] {
        var result = self
        let groups = Dictionary(grouping: indices) { self[$0].role == .thumbnail ? .other : self[$0].role }
        for (_, positions) in groups where positions.count > 1 {
            let parts = LibraryFileList.qualifiers(forSameTitled: positions.map { self[$0] })
            for (position, qualifier) in zip(positions, parts) {
                result[position].qualifier = qualifier
            }
        }
        return result
    }
}
