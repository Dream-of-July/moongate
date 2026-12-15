import Foundation

/// Ids of models the person added: `custom:` and the first 16 hex digits of the file's
/// SHA-256, so another file never reads the transcripts cached for this one.
public enum CustomASRModelID {
    public static let prefix = "custom:"

    public static func make(sha256: String) -> String {
        prefix + String(sha256.lowercased().prefix(16))
    }

    public static func isCustom(_ id: String) -> Bool {
        id.hasPrefix(prefix)
    }
}

/// Where an added model came from. Its raw value is the model's `sourceDescription`.
public enum CustomASRModelSource: String, Codable, Sendable {
    case file
    case huggingFace = "huggingface"
}

/// The built-in recognition models and the ones the person added, as one list. Built-in
/// models live in the models folder; added ones in its `custom` folder (a store only
/// takes plain file names).
public struct ASRModelLibrary: Sendable {
    public static let customFolderName = "custom"

    public let directoryURL: URL
    public let builtIn: [ASRModelInfo]
    public let custom: [ASRModelInfo]
    private let availableCapacityProvider: (@Sendable (URL) throws -> Int64?)?

    /// An id listed more than once keeps its first entry: built-in models win over added
    /// ones, so a damaged list of added models can never replace or break a built-in one.
    public init(
        directoryURL: URL,
        builtIn: ASRModelManifest = .recommendedWhisperCpp,
        custom: [ASRModelInfo] = [],
        availableCapacityProvider: (@Sendable (URL) throws -> Int64?)? = nil
    ) {
        var seen: Set<String> = []
        self.directoryURL = directoryURL
        self.builtIn = builtIn.models.filter { seen.insert($0.id).inserted }
        self.custom = custom.filter { CustomASRModelID.isCustom($0.id) && seen.insert($0.id).inserted }
        self.availableCapacityProvider = availableCapacityProvider
    }

    public var customDirectoryURL: URL {
        directoryURL.appendingPathComponent(Self.customFolderName, isDirectory: true)
    }

    public var models: [ASRModelInfo] { builtIn + custom }

    public var manifest: ASRModelManifest { ASRModelManifest(models: models) }

    public func model(id: String) -> ASRModelInfo? {
        models.first { $0.id == id }
    }

    public func isCustom(_ model: ASRModelInfo) -> Bool {
        custom.contains { $0.id == model.id }
    }

    public var builtInStore: ASRModelStore {
        ASRModelStore(directoryURL: directoryURL, availableCapacityProvider: availableCapacityProvider)
    }

    public var customStore: ASRModelStore {
        ASRModelStore(directoryURL: customDirectoryURL, availableCapacityProvider: availableCapacityProvider)
    }

    public func store(for model: ASRModelInfo) -> ASRModelStore {
        isCustom(model) ? customStore : builtInStore
    }

    /// Every model with its state on disk. A model whose state cannot be read (its folder
    /// cannot be made) is left out rather than failing the whole list. Free space is asked
    /// for once per folder, not once per model.
    public func entries() -> [ASRModelCatalogEntry] {
        let builtInStore = builtInStore.readingFreeSpaceOnce()
        let customStore = customStore.readingFreeSpaceOnce()
        return models.compactMap { model in
            let store = isCustom(model) ? customStore : builtInStore
            return (try? store.status(for: model)).map { ASRModelCatalogEntry(model: model, status: $0) }
        }
    }

    /// Where an installed, verified model is; nil for anything else.
    public func installedPath(id: String) -> String? {
        guard let model = model(id: id),
              let status = try? store(for: model).status(for: model),
              status.isInstalled else {
            return nil
        }
        return status.installedURL.path
    }

    /// Models whose file is in place, without reading the files: enough to offer them as
    /// a choice. Whether a file is intact is checked before it runs.
    public func modelsOnDisk() -> [ASRModelInfo] {
        let fm = FileManager.default
        return models.filter { fm.fileExists(atPath: store(for: $0).installedURL(for: $0).path) }
    }

    /// Installs built-in models only: added models are never downloaded by id.
    public func installer(downloader: any ASRModelDownloadClient = URLSessionASRModelDownloadClient()) -> ASRModelInstaller {
        ASRModelInstaller(manifest: ASRModelManifest(models: builtIn), store: builtInStore, downloader: downloader)
    }

    /// Removes one model's file. Removing an added model's entry from its list is the
    /// caller's part (see `CustomASRModelRegistry`).
    @discardableResult
    public func deleteFile(id: String) throws -> ASRModelInfo {
        guard let model = model(id: id) else {
            throw ASRModelCatalogError.unknownModelID(id)
        }
        try store(for: model).delete(model: model)
        return model
    }

    /// Bytes the installed models take, added ones included. Partial downloads and the
    /// app's own bookkeeping files are not counted.
    public func installedBytes() -> Int64 {
        let fm = FileManager.default
        return models.reduce(0) { total, model in
            let url = store(for: model).installedURL(for: model)
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return total + size
        }
    }

    /// Bytes of half-done downloads (`.<file>.download`) in the models folder and the added
    /// models' folder, whichever model they were for, a link whose row is gone included.
    /// They are hidden files, so a folder size that skips hidden files leaves them out.
    public func partialDownloadBytes() -> Int64 {
        let fm = FileManager.default
        return [directoryURL, customDirectoryURL].reduce(0) { total, folder in
            let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            return names.reduce(total) { subtotal, name in
                guard name.hasPrefix("."), name.hasSuffix(".download") else { return subtotal }
                let path = folder.appendingPathComponent(name, isDirectory: false).path
                let size = (try? fm.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
                return subtotal + size
            }
        }
    }
}

/// Which unfinished tasks would still run a model file: deleting it would leave them
/// waiting for a model again.
public enum ASRModelUsage {
    /// Tasks not finished or cancelled (waiting, paused, asking to continue, running,
    /// failed and waiting for a retry, or finished without subtitles and offering to try
    /// them again) that recognize on this Mac with this exact file.
    /// Paths are compared, not ids: two ids can never share a file, but a task made
    /// before an id changed still points at the file it was given.
    public static func tasks(
        using modelPath: String,
        in items: [PipelineRunner.PipelineItem]
    ) -> [PipelineRunner.PipelineItem] {
        let target = standardized(modelPath)
        guard !target.isEmpty else { return [] }
        return items.filter { item in
            mayStillRecognize(item) && standardized(item.settings.localASRModelPath) == target
        }
    }

    /// The same question for every model in a folder (Settings › Storage deletes them all).
    public static func tasks(
        usingModelsIn directory: URL,
        in items: [PipelineRunner.PipelineItem]
    ) -> [PipelineRunner.PipelineItem] {
        let folder = standardized(directory.path)
        guard !folder.isEmpty else { return [] }
        return items.filter { item in
            let path = standardized(item.settings.localASRModelPath)
            return mayStillRecognize(item) && path.hasPrefix(folder + "/")
        }
    }

    static func mayStillRecognize(_ item: PipelineRunner.PipelineItem) -> Bool {
        switch item.stage {
        case .queued, .downloading, .translating, .burning, .failed:
            break
        case .done where item.partialFailure:
            // "Retry subtitles" recognizes again with the same file.
            break
        case .cancelling, .cancelled, .done:
            return false
        }
        guard item.settings.localASREnabled else { return false }
        let request = item.request
        return item.chineseMode != .off
            || [.forceLocalASR, .preferLocalASR, .compareLocalASR].contains(request.subtitleSourcePolicy)
            || request.subtitleTracks.contains { $0.sourceKind == .localASR }
    }

    private static func standardized(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var standardized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        while standardized.count > 1 && standardized.hasSuffix("/") { standardized.removeLast() }
        return standardized
    }
}
