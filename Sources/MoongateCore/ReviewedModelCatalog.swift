import Foundation
import CryptoKit

/// Only reviewed artifacts can be suggested. Downloads go through the same
/// SHA-256, byte limit and Whisper header checks as manually added files.
public struct ReviewedModel: Codable, Equatable, Identifiable, Sendable {
    public let name: String
    public let language: String
    public let license: String
    public let repository: String
    public let file: String
    public let revision: String
    public let size: Int64
    public let sha256: String

    public var id: String { repository + "/" + file }

    public func matches(_ url: URL) -> Bool {
        guard let link = HuggingFaceModelLink.parse(url.absoluteString) else { return false }
        return link.repository == repository && link.filePath == file
    }

    public var metadata: HuggingFaceModelMetadata? {
        guard !name.isEmpty, name.count <= 72, !name.contains(where: { $0.isNewline }),
              ["en", "ja", "zh", "multi"].contains(language),
              ["mit", "apache-2.0"].contains(license),
              HuggingFaceModelMetadataClient.isHex(revision, length: 40),
              HuggingFaceModelMetadataClient.isHex(sha256, length: 64),
              sha256 == sha256.lowercased(),
              (CustomASRModelImporter.minimumFileSize...CustomASRModelImporter.maximumFileSize).contains(size),
              !file.contains("/"), !file.contains("%"), !file.contains("?"),
              repository.split(separator: "/").count == 2,
              let link = HuggingFaceModelLink.parse("https://huggingface.co/\(repository)/resolve/\(revision)/\(file)"),
              link.repository == repository, link.filePath == file, link.revision == revision else { return nil }
        return HuggingFaceModelMetadata(link: link, sizeBytes: size, sha256: sha256, reviewedName: name)
    }

    public static let bundled: [ReviewedModel] = [
        ReviewedModel(
            name: "Belle Turbo", language: "zh", license: "apache-2.0",
            repository: "BELLE-2/Belle-whisper-large-v3-turbo-zh-ggml", file: "ggml-model.bin",
            revision: "0a7f57392b773254eb60da8e49c7c683af369625", size: 1624555275,
            sha256: "2a3bba5bfdb4d4da3d9949a83b405711727ca1941d4d5810895e077eb3cb4d99"
        ),
        ReviewedModel(
            name: "Kotoba v2.0 q5_0", language: "ja", license: "apache-2.0",
            repository: "kotoba-tech/kotoba-whisper-v2.0-ggml", file: "ggml-kotoba-whisper-v2.0-q5_0.bin",
            revision: "e3a0cf6a62b95911703cfb97d819292e058f12c3", size: 537819875,
            sha256: "4a3b92192b5d3578ff854a5876213e2e27af0c2d357492c2d14271e82c303658"
        ),
        ReviewedModel(
            name: "Distil Large v3.5", language: "en", license: "mit",
            repository: "distil-whisper/distil-large-v3.5-ggml", file: "ggml-model.bin",
            revision: "960ecb5c2ecfba3ebb9ebe485c1032ec266cf436", size: 1519521155,
            sha256: "ec2498919b498c5f6b00041adb45650124b3cd9f26f545fffa8f5d11c28dcf26"
        ),
        ReviewedModel(
            name: "Large v3 Turbo q8_0", language: "multi", license: "mit",
            repository: "ggerganov/whisper.cpp", file: "ggml-large-v3-turbo-q8_0.bin",
            revision: "5359861c739e955e79d9a303bcbc70fb988958b1", size: 874188075,
            sha256: "317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1"
        ),
    ]

    /// Only supersede copies installed by the catalog itself. Never touch a
    /// manual import, a different file in the same repo, or a queued task's file.
    public static func obsolete(
        after update: HuggingFaceModelMetadata, in records: [CustomASRModelRecord]
    ) -> [CustomASRModelRecord] {
        guard update.reviewedName != nil,
              records.contains(where: { $0.id == update.modelID && $0.sha256 == update.sha256 && $0.reviewed == true })
        else { return [] }
        return records.filter { old in
            guard old.reviewed == true, old.source == .huggingFace, old.id != update.modelID,
                  HuggingFaceModelMetadataClient.isHex(old.sha256, length: 64),
                  old.id == CustomASRModelID.make(sha256: old.sha256),
                  old.fileName == String(old.sha256.prefix(16)) + ".bin",
                  let text = old.sourceURL, let link = HuggingFaceModelLink.parse(text) else { return false }
            return link.repository == update.link.repository && link.filePath == update.link.filePath
        }
    }

    /// A runtime with unknown provenance is not a verified upgrade.
    public static func supportsRuntime(at path: String?) -> Bool {
        guard let path, FileManager.default.isExecutableFile(atPath: path) else { return false }
        let executable = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let bin = executable.deletingLastPathComponent()
        let root = bin.deletingLastPathComponent()
        if executable.lastPathComponent == "whisper-cli", bin.lastPathComponent == "bin",
           ["/opt/homebrew/Cellar/whisper.cpp", "/usr/local/Cellar/whisper.cpp"].contains(root.deletingLastPathComponent().path) {
            return supportsVersion(root.lastPathComponent)
        }
        for directory in [bin, root] {
            let url = directory.appendingPathComponent(ASRRuntimeLocator.runtimeManifestFileName)
            guard let data = try? Data(contentsOf: url),
                  let manifest = try? ASRJSON.makeDecoder().decode(ASRRuntimeBundleManifest.self, from: data) else { continue }
            for runtime in manifest.runtimes where runtime.provider == "whisper.cpp"
                && ASRRuntimeLocator.matchesCurrentRuntime(runtime) && supportsVersion(runtime.version) {
                if runtime.executableURL(relativeTo: directory).resolvingSymlinksInPath() == executable,
                   (try? runtime.verifiedRuntimeInfo(relativeTo: directory)) != nil { return true }
            }
        }
        return false
    }

    static func supportsVersion(_ version: String) -> Bool {
        guard version.range(of: #"^v?[0-9]+\.[0-9]+\.[0-9]+(_[0-9]+)?$"#, options: .regularExpression) != nil else { return false }
        let core = version.drop(while: { $0 == "v" }).prefix(while: { $0 != "_" })
        let parts = core.split(separator: ".").compactMap { Int($0) }
        return parts.count == 3 && !parts.lexicographicallyPrecedes([1, 9, 3])
    }
}

public actor ReviewedModelCatalog {
    public static let shared = ReviewedModelCatalog()
    struct Payload: Codable { let sequence: Int; let models: [ReviewedModel] }
    struct Envelope: Codable { let payload: Data; let signature: Data }
    enum Failure: Error { case invalid }
    static let limit = 262_144

    static func verify(_ data: Data, key: Data) throws -> Payload {
        guard data.count <= limit else { throw Failure.invalid }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: key)
        guard publicKey.isValidSignature(envelope.signature, for: envelope.payload) else { throw Failure.invalid }
        let list = try JSONDecoder().decode(Payload.self, from: envelope.payload)
        let models = list.models
        guard list.sequence > 0, (1...128).contains(models.count),
              Set(models.map(\.id)).count == models.count,
              Set(models.compactMap { $0.metadata?.modelID }).count == models.count else { throw Failure.invalid }
        return list
    }

    /// The release feed's sibling models.json carries a signed, complete list.
    /// Missing, malformed, stale or unsigned updates never replace the last good list.
    func refresh(cache: URL, key: Data, now: Date, fetch: () async throws -> Data) async -> [ReviewedModel] {
        let file = cache.appendingPathComponent("models.json")
        let marker = cache.appendingPathComponent("checked")
        let old = (try? Data(contentsOf: file)).flatMap { try? Self.verify($0, key: key) }
        let fallback = old?.models ?? ReviewedModel.bundled
        if let date = try? marker.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           (0..<86_400).contains(now.timeIntervalSince(date)) { return fallback }
        do {
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            try Data().write(to: marker, options: .atomic)
            let data = try await fetch()
            let new = try Self.verify(data, key: key)
            guard new.sequence > (old?.sequence ?? 0) else { return fallback }
            try data.write(to: file, options: .atomic)
            return new.models
        } catch { return fallback }
    }

    public func available() async -> [ReviewedModel] {
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let url = URL(string: feed), url.scheme == "https", url.host != nil,
              let encoded = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              let key = Data(base64Encoded: encoded), key.count == 32,
              let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return ReviewedModel.bundled }
        let cache = base.appendingPathComponent("Moongate/ReviewedModels", isDirectory: true)
        return await refresh(cache: cache, key: key, now: Date()) {
            let session = HuggingFaceModelMetadataClient.makeSession()
            defer { session.invalidateAndCancel() }
            let address = url.deletingLastPathComponent().appendingPathComponent("models.json")
            let (bytes, response) = try await session.bytes(from: address)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url == address, response.expectedContentLength <= Self.limit else { throw Failure.invalid }
            var data = Data()
            for try await byte in bytes {
                guard data.count < Self.limit else { throw Failure.invalid }
                data.append(byte)
            }
            return data
        }
    }
}
