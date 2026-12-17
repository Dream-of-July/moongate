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
    public var reviewed: Bool?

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

    /// Adding from a file and finishing a link download can end at the same moment, on
    /// different threads: each reads, changes and writes the list under this lock, so
    /// neither entry is lost.
    private static let editLock = NSLock()

    public func upsert(_ record: CustomASRModelRecord) throws {
        try Self.editLock.withLock {
            var records = load().filter { $0.id != record.id }
            records.append(record)
            try save(records)
        }
    }

    public func remove(id: String) throws {
        try Self.editLock.withLock {
            let records = load()
            guard records.contains(where: { $0.id == id }) else { return }
            try save(records.filter { $0.id != id })
        }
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
    ///
    /// The copy is what runs, so the copy is what is checked: its header, size and
    /// SHA-256 must match what was read from the chosen file. A file that changes while
    /// it is being added (still downloading, saved over) is not added. A link is followed
    /// to its file first, so the models folder never holds a link to a file elsewhere.
    public static func importFile(
        at chosenURL: URL,
        modelsDirectory: URL,
        minimumFileSize: Int64 = minimumFileSize,
        now: Date = Date()
    ) throws -> CustomASRModelRecord {
        let sourceURL = chosenURL.resolvingSymlinksInPath()
        guard isRegularFile(sourceURL) else { throw CustomASRModelError.unreadable }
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
           (try? ASRModelStore(directoryURL: library.customDirectoryURL).status(for: existing.modelInfo).isInstalled) == true {
            return existing
        }

        try fm.createDirectory(at: library.customDirectoryURL, withIntermediateDirectories: true)
        let staged = library.customDirectoryURL.appendingPathComponent(".\(fileName).adding", isDirectory: false)
        try? fm.removeItem(at: staged)
        defer { try? fm.removeItem(at: staged) }
        do {
            try fm.copyItem(at: sourceURL, to: staged)
        } catch {
            throw isOutOfSpace(error) ? CustomASRModelError.insufficientSpace : CustomASRModelError.copyFailed
        }
        // The bytes that will run are the bytes that were checked.
        guard isRegularFile(staged),
              (try? GGMLModelHeader.read(staged)) == header,
              (try? fileSize(staged)) == size,
              (try? ASRModelStore.sha256(of: staged)) == digest else {
            throw CustomASRModelError.copyFailed
        }
        do {
            if fm.fileExists(atPath: destination.path) {
                // A file under this name that is not a verified copy (the list was lost,
                // or the file was damaged): the copy just checked takes its place.
                _ = try fm.replaceItemAt(destination, withItemAt: staged)
            } else {
                try fm.moveItem(at: staged, to: destination)
            }
        } catch {
            throw CustomASRModelError.copyFailed
        }
        ASRModelStore.seedVerifiedHash(digest, for: destination)

        let record = CustomASRModelRecord(
            id: id,
            displayName: chosenURL.deletingPathExtension().lastPathComponent,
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

    /// A plain file: not a folder, a link, a pipe or a device.
    static func isRegularFile(_ url: URL) -> Bool {
        let type = (try? FileManager.default.attributesOfItem(atPath: url.path)[.type]) as? FileAttributeType
        return type == .typeRegular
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

// MARK: - Adding a model from a Hugging Face link

/// A link to a `.bin` file on huggingface.co, as copied from the file page or its
/// download button: `https://huggingface.co/<org>/<repo>/(resolve|blob)/<rev>/<path>.bin`.
public struct HuggingFaceModelLink: Equatable, Sendable {
    public static let host = "huggingface.co"

    public let repository: String
    /// Percent-encoded, as it appears in the link.
    public let revision: String
    /// Percent-encoded path of the file in the repository.
    public let filePath: String

    public init(repository: String, revision: String, filePath: String) {
        self.repository = repository
        self.revision = revision
        self.filePath = filePath
    }

    /// The file itself (`resolve`, never the `blob` page).
    public var resolveURL: URL {
        URL(string: "https://\(Self.host)/\(repository)/resolve/\(revision)/\(filePath)")!
    }

    public var fileName: String {
        let last = filePath.split(separator: "/").last.map(String.init) ?? filePath
        return last.removingPercentEncoding ?? last
    }

    /// The same file at one commit, so a download that continues later gets the same bytes.
    public func pinned(toCommit commit: String) -> HuggingFaceModelLink {
        HuggingFaceModelLink(repository: repository, revision: commit, filePath: filePath)
    }

    /// `blob` becomes `resolve` and `?download=true` is dropped; any other query, a
    /// fragment, `..`, another host, http, or a file that is not `.bin` is refused.
    public static func parse(_ text: String) -> HuggingFaceModelLink? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == host,
              components.user == nil, components.password == nil,
              components.port == nil || components.port == 443,
              components.fragment == nil else {
            return nil
        }
        if let query = components.queryItems ?? (components.percentEncodedQuery == nil ? nil : []) {
            guard query.count == 1, query[0].name == "download", query[0].value == "true" else { return nil }
        }
        let parts = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        // "", org, repo, kind, revision, path...
        guard parts.count >= 6, parts[0].isEmpty, parts[3] == "resolve" || parts[3] == "blob" else { return nil }
        let names = parts[1...2]
        guard names.allSatisfy(isRepositoryName) else { return nil }
        let revision = parts[4]
        let path = Array(parts[5...])
        guard isSafeSegment(revision, allowsSlash: true), path.allSatisfy({ isSafeSegment($0, allowsSlash: false) }),
              let last = path.last?.removingPercentEncoding, last.lowercased().hasSuffix(".bin"), last.count > 4 else {
            return nil
        }
        return HuggingFaceModelLink(
            repository: names.joined(separator: "/"),
            revision: revision,
            filePath: path.joined(separator: "/")
        )
    }

    private static func isRepositoryName(_ text: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        return !text.isEmpty && text != "." && text != ".."
            && text.unicodeScalars.allSatisfy(allowed.contains)
    }

    private static func isSafeSegment(_ encoded: String, allowsSlash: Bool) -> Bool {
        guard let decoded = encoded.removingPercentEncoding, !decoded.isEmpty,
              !decoded.contains("\\"), !decoded.contains("?"), !decoded.contains("#") else {
            return false
        }
        if decoded.contains("/") && !allowsSlash { return false }
        return decoded.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

/// What Hugging Face says about a linked file before anything is downloaded.
public struct HuggingFaceModelMetadata: Equatable, Sendable {
    /// Pinned to the commit Hugging Face answered with, when it named one.
    public let link: HuggingFaceModelLink
    public let sizeBytes: Int64
    public let sha256: String

    public let reviewedName: String?

    public init(link: HuggingFaceModelLink, sizeBytes: Int64, sha256: String, reviewedName: String? = nil) {
        self.reviewedName = reviewedName
        self.link = link
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
    }

    public var modelID: String { CustomASRModelID.make(sha256: sha256) }

    /// The model the installer downloads: resumed, checked against the SHA-256, and
    /// placed as `custom/<sha16>.bin`.
    public var modelInfo: ASRModelInfo {
        let id = modelID
        let fileName = String(id.dropFirst(CustomASRModelID.prefix.count)) + ".bin"
        return ASRModelInfo(
            id: id,
            displayName: reviewedName ?? (link.fileName as NSString).deletingPathExtension,
            fileName: fileName,
            downloadURL: link.resolveURL,
            sizeBytes: sizeBytes,
            sha256: sha256,
            memoryRequiredMB: Int((Double(sizeBytes) * 1.3 / 1_048_576).rounded(.up)) + 512,
            license: "",
            sourceDescription: CustomASRModelSource.huggingFace.rawValue
        )
    }
}

public enum HuggingFaceLinkError: Error, Equatable, Sendable {
    case invalidLink
    case needsLogin
    case notFound
    /// No SHA-256 to check the download against.
    case noChecksum
    case tooLarge
    case tooSmall
    case network
}

/// Where model files may be downloaded from: https only, and for added models only
/// Hugging Face and its download hosts.
public struct ModelDownloadHostPolicy: Equatable, Sendable {
    /// nil: any host (built-in models, pinned by SHA-256 in the app).
    public let allowedDomains: [String]?

    public init(allowedDomains: [String]?) {
        self.allowedDomains = allowedDomains
    }

    public static let anyHTTPS = ModelDownloadHostPolicy(allowedDomains: nil)
    public static let huggingFace = ModelDownloadHostPolicy(allowedDomains: ["huggingface.co", "hf.co"])

    public func permits(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        guard let allowedDomains else { return true }
        return allowedDomains.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}

/// Asks Hugging Face for a file's size and SHA-256 with one HEAD request, before
/// anything is downloaded. Redirects on huggingface.co itself (a renamed repository) are
/// followed; the first one to another host is where the answer is read.
public struct HuggingFaceModelMetadataClient: Sendable {
    public static let timeout: TimeInterval = 15
    static let maximumRedirects = 5

    private let session: URLSession
    private let userAgent: String

    public init(session: URLSession = HuggingFaceModelMetadataClient.makeSession(), userAgent: String) {
        self.session = session
        self.userAgent = userAgent
    }

    /// No cookies, no cache, no stored credentials.
    public static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        return URLSession(configuration: configuration)
    }

    public func metadata(
        for link: HuggingFaceModelLink,
        maximumFileSize: Int64 = CustomASRModelImporter.maximumFileSize,
        minimumFileSize: Int64 = CustomASRModelImporter.minimumFileSize
    ) async throws -> HuggingFaceModelMetadata {
        var url = link.resolveURL
        for _ in 0...Self.maximumRedirects {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.timeout)
            request.httpMethod = "HEAD"
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            let response: URLResponse
            do {
                (_, response) = try await session.data(for: request, delegate: RefuseRedirects.shared)
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                throw HuggingFaceLinkError.network
            }
            guard let http = response as? HTTPURLResponse else { throw HuggingFaceLinkError.network }
            switch http.statusCode {
            case 300..<400:
                guard let location = http.value(forHTTPHeaderField: "Location"),
                      let target = URL(string: location, relativeTo: url)?.absoluteURL else {
                    throw HuggingFaceLinkError.network
                }
                if target.host?.lowercased() == url.host?.lowercased() {
                    guard target.scheme?.lowercased() == "https" else { throw HuggingFaceLinkError.network }
                    url = target
                    continue
                }
                return try Self.metadata(from: http, link: link, maximum: maximumFileSize, minimum: minimumFileSize)
            case 200..<300:
                return try Self.metadata(from: http, link: link, maximum: maximumFileSize, minimum: minimumFileSize)
            case 401, 403:
                throw Self.isMissing(http) ? HuggingFaceLinkError.notFound : HuggingFaceLinkError.needsLogin
            case 404, 410:
                throw HuggingFaceLinkError.notFound
            default:
                throw HuggingFaceLinkError.network
            }
        }
        throw HuggingFaceLinkError.network
    }

    /// Hugging Face answers 401 for a repository that does not exist as well as for one
    /// that needs a sign-in; its error code tells them apart.
    static func isMissing(_ response: HTTPURLResponse) -> Bool {
        let code = response.value(forHTTPHeaderField: "X-Error-Code") ?? ""
        return ["RepoNotFound", "EntryNotFound", "RevisionNotFound"].contains(code)
    }

    static func metadata(
        from response: HTTPURLResponse,
        link: HuggingFaceModelLink,
        maximum: Int64,
        minimum: Int64
    ) throws -> HuggingFaceModelMetadata {
        guard let sha256 = sha256(fromETag: response.value(forHTTPHeaderField: "X-Linked-ETag")),
              let sizeText = response.value(forHTTPHeaderField: "X-Linked-Size"),
              let size = Int64(sizeText.trimmingCharacters(in: .whitespaces)), size > 0 else {
            throw HuggingFaceLinkError.noChecksum
        }
        if size > maximum { throw HuggingFaceLinkError.tooLarge }
        if size < minimum { throw HuggingFaceLinkError.tooSmall }
        let commit = response.value(forHTTPHeaderField: "X-Repo-Commit")?.trimmingCharacters(in: .whitespaces).lowercased()
        let pinned = commit.flatMap { isHex($0, length: 40) ? link.pinned(toCommit: $0) : nil } ?? link
        return HuggingFaceModelMetadata(link: pinned, sizeBytes: size, sha256: sha256)
    }

    /// `"d757…"` or `W/"d757…"` → the 64 hex digits, or nil.
    static func sha256(fromETag etag: String?) -> String? {
        guard var value = etag?.trimmingCharacters(in: .whitespaces) else { return nil }
        if value.hasPrefix("W/") { value.removeFirst(2) }
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased()
        return isHex(value, length: 64) ? value : nil
    }

    static func isHex(_ text: String, length: Int) -> Bool {
        text.count == length && text.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdef").contains($0) }
    }

    /// Every redirect comes back to `metadata(for:)`, which decides.
    final class RefuseRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        static let shared = RefuseRedirects()

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            nil
        }
    }
}

public enum HuggingFaceModelImporter {
    /// Free space the download needs, after what an earlier attempt already has.
    public static func requiredFreeBytes(for metadata: HuggingFaceModelMetadata, modelsDirectory: URL) -> Int64 {
        ASRModelStore(directoryURL: customDirectory(modelsDirectory)).requiredFreeBytes(for: metadata.modelInfo)
    }

    /// Whether the volume has that space now.
    public static func hasRoom(
        for metadata: HuggingFaceModelMetadata,
        modelsDirectory: URL,
        availableCapacityProvider: (@Sendable (URL) throws -> Int64?)? = nil
    ) -> Bool {
        let store = ASRModelStore(directoryURL: customDirectory(modelsDirectory), availableCapacityProvider: availableCapacityProvider)
        return (try? store.status(for: metadata.modelInfo).state) != .insufficientDiskSpace
    }

    /// A download the person gave up on after it failed: its partial file goes.
    public static func discardPartialDownload(of metadata: HuggingFaceModelMetadata, modelsDirectory: URL) {
        let staged = ASRModelStore(directoryURL: customDirectory(modelsDirectory)).stagedURL(for: metadata.modelInfo)
        try? FileManager.default.removeItem(at: staged)
        try? FileManager.default.removeItem(at: ASRModelDownloadResumeInfo.url(forPartialFile: staged))
    }

    static func customDirectory(_ modelsDirectory: URL) -> URL {
        modelsDirectory.appendingPathComponent(ASRModelLibrary.customFolderName, isDirectory: true)
    }

    /// Downloads the file through the model installer (resumable, checked against the
    /// SHA-256 Hugging Face gave), checks it is a whisper.cpp model, and lists it last.
    /// A file that is not a model is deleted.
    public static func install(
        _ metadata: HuggingFaceModelMetadata,
        modelsDirectory: URL,
        downloader: any ASRModelDownloadClient = URLSessionASRModelDownloadClient(hostPolicy: .huggingFace),
        availableCapacityProvider: (@Sendable (URL) throws -> Int64?)? = nil,
        now: Date = Date(),
        progress: @escaping @Sendable (ASRProgress) -> Void
    ) async throws -> ASRModelStatus {
        let library = ASRModelLibrary.withAddedModels(directoryURL: modelsDirectory, builtIn: ASRModelManifest(models: []))
        let model = metadata.modelInfo
        let store = ASRModelStore(directoryURL: library.customDirectoryURL, availableCapacityProvider: availableCapacityProvider)
        let installer = ASRModelInstaller(
            manifest: ASRModelManifest(models: [model]),
            store: store,
            downloader: downloader
        )
        let status = try await installer.installModel(id: model.id, progress: progress)
        let header: GGMLModelHeader
        do {
            guard try status.installedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(metadata.sizeBytes) else {
                throw CustomASRModelError.notAModel
            }
            header = try GGMLModelHeader.read(status.installedURL)
        } catch {
            try? FileManager.default.removeItem(at: status.installedURL)
            throw CustomASRModelError.notAModel
        }
        let existing = library.registry.load().first { $0.id == model.id }
        var record = CustomASRModelRecord(
            id: model.id,
            displayName: existing?.displayName ?? model.displayName,
            fileName: model.fileName,
            sizeBytes: model.sizeBytes,
            sha256: model.sha256,
            source: existing?.source ?? .huggingFace,
            sourceURL: existing?.sourceURL ?? metadata.link.resolveURL.absoluteString,
            header: .init(header),
            addedAt: existing?.addedAt ?? now
        )
        record.reviewed = existing?.reviewed ?? (metadata.reviewedName != nil)
        try library.registry.upsert(record)
        return status
    }
}
