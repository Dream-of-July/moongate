import Foundation

// MARK: - The ggml file header

/// The first 48 bytes of a whisper.cpp model file: the ggml magic and the model's
/// shape. Checking them turns away files that are not whisper models before they are
/// copied or run. It is not a security boundary: only the person's own files and files
/// from Hugging Face are ever added.
public struct GGMLModelHeader: Codable, Equatable, Sendable {
    public static let byteCount = 48
    /// Bytes 6c 6d 67 67 on disk. A GGUF file (a newer format whisper.cpp does not load
    /// for speech) starts with "GGUF" and is turned away by this check.
    static let magic: UInt32 = 0x6767_6d6c

    public var vocabularySize: Int32
    public var audioContext: Int32
    public var audioState: Int32
    public var audioHeads: Int32
    public var audioLayers: Int32
    public var textContext: Int32
    public var textState: Int32
    public var textHeads: Int32
    public var textLayers: Int32
    public var mels: Int32
    /// Recorded, not checked: newer quantizations (k-quants) use values older files lack.
    public var ftype: Int32

    public init(
        vocabularySize: Int32, audioContext: Int32, audioState: Int32, audioHeads: Int32, audioLayers: Int32,
        textContext: Int32, textState: Int32, textHeads: Int32, textLayers: Int32, mels: Int32, ftype: Int32
    ) {
        self.vocabularySize = vocabularySize
        self.audioContext = audioContext
        self.audioState = audioState
        self.audioHeads = audioHeads
        self.audioLayers = audioLayers
        self.textContext = textContext
        self.textState = textState
        self.textHeads = textHeads
        self.textLayers = textLayers
        self.mels = mels
        self.ftype = ftype
    }

    /// Reads and checks the header of a whisper.cpp model.
    public static func read(_ url: URL) throws -> GGMLModelHeader {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw CustomASRModelError.unreadable
        }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: byteCount)) ?? Data()
        return try parse(data)
    }

    public static func parse(_ data: Data) throws -> GGMLModelHeader {
        guard data.count >= byteCount else { throw CustomASRModelError.notAModel }
        let bytes = [UInt8](data.prefix(byteCount))
        func word(_ index: Int) -> UInt32 {
            let offset = index * 4
            return UInt32(bytes[offset])
                | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16
                | UInt32(bytes[offset + 3]) << 24
        }
        func value(_ index: Int) -> Int32 { Int32(bitPattern: word(index)) }
        guard word(0) == magic else { throw CustomASRModelError.notAModel }
        let header = GGMLModelHeader(
            vocabularySize: value(1), audioContext: value(2), audioState: value(3), audioHeads: value(4),
            audioLayers: value(5), textContext: value(6), textState: value(7), textHeads: value(8),
            textLayers: value(9), mels: value(10), ftype: value(11)
        )
        guard header.isWhisperShape else { throw CustomASRModelError.notAModel }
        return header
    }

    /// The shape every whisper model shares (30 s of audio, 448 text tokens) and ranges
    /// that cover every released size and fine-tune.
    var isWhisperShape: Bool {
        audioContext == 1_500
            && textContext == 448
            && (mels == 80 || mels == 128)
            && (1...64).contains(audioLayers)
            && (1...64).contains(textLayers)
            && (50_000...60_000).contains(vocabularySize)
    }
}

public enum CustomASRModelError: Error, Equatable, Sendable {
    /// Not a whisper.cpp model: wrong magic (a GGUF file included), a header that is cut
    /// short, or a shape no whisper model has.
    case notAModel
    case tooSmall
    case tooLarge
    case unreadable
    case insufficientSpace
    case copyFailed
}

// MARK: - The list of added models

/// One model the person added. The original location of a chosen file is never kept.
public struct CustomASRModelRecord: Codable, Equatable, Sendable {
    public struct Header: Codable, Equatable, Sendable {
        public var nVocab: Int32
        public var audioLayers: Int32
        public var textLayers: Int32
        public var mels: Int32
        public var ftype: Int32

        public init(_ header: GGMLModelHeader) {
            nVocab = header.vocabularySize
            audioLayers = header.audioLayers
            textLayers = header.textLayers
            mels = header.mels
            ftype = header.ftype
        }
    }

    public var id: String
    public var displayName: String
    public var fileName: String
    public var sizeBytes: Int64
    public var sha256: String
    public var source: CustomASRModelSource
    public var sourceURL: String?
    public var header: Header
    public var addedAt: Date

    public init(
        id: String, displayName: String, fileName: String, sizeBytes: Int64, sha256: String,
        source: CustomASRModelSource, sourceURL: String? = nil, header: Header, addedAt: Date
    ) {
        self.id = id
        self.displayName = displayName
        self.fileName = fileName
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.source = source
        self.sourceURL = sourceURL
        self.header = header
        self.addedAt = addedAt
    }

    /// The model as the rest of the app sees it. Added models are never downloaded by
    /// id, so the address only says where the file came from.
    public var modelInfo: ASRModelInfo {
        ASRModelInfo(
            id: id,
            displayName: displayName,
            fileName: fileName,
            downloadURL: sourceURL.flatMap(URL.init(string:)) ?? URL(string: "moongate-model://custom/\(fileName)")!,
            sizeBytes: sizeBytes,
            sha256: sha256,
            memoryRequiredMB: Int((Double(sizeBytes) * 1.3 / 1_048_576).rounded(.up)) + 512,
            license: "",
            sourceDescription: source.rawValue
        )
    }
}

/// `models/custom/index.json`, written atomically. A missing or unreadable list is an
/// empty one: the files stay, and adding them again brings them back.
public struct CustomASRModelRegistry: Sendable {
    public static let fileName = "index.json"
    static let schema = 1

    private struct Stored: Codable {
        var schema: Int
        var models: [CustomASRModelRecord]
    }

    public let directoryURL: URL

    public init(directoryURL: URL) {
        self.directoryURL = directoryURL
    }

    public var fileURL: URL {
        directoryURL.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    public func load() -> [CustomASRModelRecord] {
        guard let data = try? Data(contentsOf: fileURL),
              let stored = try? Self.decoder.decode(Stored.self, from: data),
              stored.schema <= Self.schema else {
            return []
        }
        return stored.models.filter { CustomASRModelID.isCustom($0.id) }
    }

    public func save(_ records: [CustomASRModelRecord]) throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let data = try Self.encoder.encode(Stored(schema: Self.schema, models: records))
        try data.write(to: fileURL, options: .atomic)
    }

    public func upsert(_ record: CustomASRModelRecord) throws {
        var records = load().filter { $0.id != record.id }
        records.append(record)
        try save(records)
    }

    public func remove(id: String) throws {
        let records = load()
        guard records.contains(where: { $0.id == id }) else { return }
        try save(records.filter { $0.id != id })
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

extension ASRModelLibrary {
    /// The built-in models and the ones listed in the models folder's `custom` folder.
    public static func withAddedModels(
        directoryURL: URL,
        builtIn: ASRModelManifest = .recommendedWhisperCpp,
        availableCapacityProvider: (@Sendable (URL) throws -> Int64?)? = nil
    ) -> ASRModelLibrary {
        let registry = CustomASRModelRegistry(
            directoryURL: directoryURL.appendingPathComponent(customFolderName, isDirectory: true)
        )
        return ASRModelLibrary(
            directoryURL: directoryURL,
            builtIn: builtIn,
            custom: registry.load().map(\.modelInfo),
            availableCapacityProvider: availableCapacityProvider
        )
    }

    public var registry: CustomASRModelRegistry {
        CustomASRModelRegistry(directoryURL: customDirectoryURL)
    }

    /// Removes a model: its file, and for an added model its entry in the list.
    public func delete(id: String) throws {
        let model = try deleteFile(id: id)
        if isCustom(model) {
            try registry.remove(id: id)
        }
    }
}

// MARK: - Adding a file from this Mac

public enum CustomASRModelImporter {
    public static let minimumFileSize: Int64 = 10 * 1_000_000
    public static let maximumFileSize: Int64 = 4 << 30

    /// Checks the file, copies it into the models folder as `custom/<sha16>.bin` (a clone
    /// on the same APFS volume, so no extra space), and lists it. Adding the same file
    /// again only returns the model already there.
    public static func importFile(
        at sourceURL: URL,
        modelsDirectory: URL,
        minimumFileSize: Int64 = minimumFileSize,
        now: Date = Date()
    ) throws -> CustomASRModelRecord {
        let header = try GGMLModelHeader.read(sourceURL)
        let size = try fileSize(sourceURL)
        try checkSize(size, minimum: minimumFileSize)
        let digest: String
        do {
            digest = try ASRModelStore.sha256(of: sourceURL)
        } catch {
            throw CustomASRModelError.unreadable
        }
        let library = ASRModelLibrary.withAddedModels(directoryURL: modelsDirectory, builtIn: ASRModelManifest(models: []))
        let id = CustomASRModelID.make(sha256: digest)
        let fileName = String(id.dropFirst(CustomASRModelID.prefix.count)) + ".bin"
        let destination = library.customDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
        let fm = FileManager.default

        if let existing = library.registry.load().first(where: { $0.id == id }),
           fm.fileExists(atPath: destination.path) {
            return existing
        }

        try fm.createDirectory(at: library.customDirectoryURL, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: destination.path) {
            let staged = library.customDirectoryURL.appendingPathComponent(".\(fileName).adding", isDirectory: false)
            try? fm.removeItem(at: staged)
            do {
                try fm.copyItem(at: sourceURL, to: staged)
                try fm.moveItem(at: staged, to: destination)
            } catch {
                try? fm.removeItem(at: staged)
                throw isOutOfSpace(error) ? CustomASRModelError.insufficientSpace : CustomASRModelError.copyFailed
            }
        }
        ASRModelStore.seedVerifiedHash(digest, for: destination)

        let record = CustomASRModelRecord(
            id: id,
            displayName: sourceURL.deletingPathExtension().lastPathComponent,
            fileName: fileName,
            sizeBytes: size,
            sha256: digest,
            source: .file,
            header: .init(header),
            addedAt: now
        )
        try library.registry.upsert(record)
        return record
    }

    static func checkSize(_ size: Int64, minimum: Int64) throws {
        if size < minimum { throw CustomASRModelError.tooSmall }
        if size > maximumFileSize { throw CustomASRModelError.tooLarge }
    }

    static func fileSize(_ url: URL) throws -> Int64 {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value else {
            throw CustomASRModelError.unreadable
        }
        return size
    }

    static func isOutOfSpace(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError { return true }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(ENOSPC) {
            return true
        }
        return nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC)
    }
}
