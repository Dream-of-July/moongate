import CryptoKit
import XCTest
@testable import MoongateCore

final class ReviewedModelCatalogTests: XCTestCase {
    private let signer = Curve25519.Signing.PrivateKey()
    private var key: Data { signer.publicKey.rawRepresentation }

    private func envelope(_ models: [ReviewedModel], sequence: Int = 1) throws -> Data {
        let body = try JSONEncoder().encode(ReviewedModelCatalog.Payload(sequence: sequence, models: models))
        let signed = try signer.signature(for: body)
        return try JSONEncoder().encode(ReviewedModelCatalog.Envelope(payload: body, signature: signed))
    }

    func testReviewedRuntimeRequiresMatchingArchitecturePlatformVersionAndContent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("whisper-cli")
        let bytes = Data("test executable".utf8)
        try bytes.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        func install(_ version: String = "1.9.3", platform: String = ASRRuntimeLocator.currentPlatform,
                     architecture: String = ASRRuntimeLocator.currentArchitecture, digest: String? = nil) throws -> Bool {
            let runtime = try ASRRuntimeBundleInfo(provider: "whisper.cpp", platform: platform, architecture: architecture,
                version: version, executableRelativePath: "whisper-cli", sha256: digest ?? hash, license: "MIT",
                sourceDescription: "local runtime test")
            let manifest = try ASRRuntimeBundleManifest(runtimes: [runtime])
            try ASRJSON.makeEncoder().encode(manifest).write(to: root.appendingPathComponent(ASRRuntimeLocator.runtimeManifestFileName))
            return ReviewedModel.supportsRuntime(at: file.path)
        }
        XCTAssertTrue(try install())
        XCTAssertFalse(try install("1.8.6"))
        XCTAssertFalse(try install(platform: "linux"))
        XCTAssertFalse(try install(architecture: ASRRuntimeLocator.currentArchitecture == "arm64" ? "x86_64" : "arm64"))
        XCTAssertFalse(try install(digest: String(repeating: "0", count: 64)))
    }

    func testBundledEntriesAreDistinctPinnedModels() throws {
        let entries = ReviewedModel.bundled
        XCTAssertEqual(entries.map(\.language), ["zh","ja","en","multi"])
        let bytes = try envelope(entries)
        let verified = try ReviewedModelCatalog.verify(bytes, key: key)
        XCTAssertEqual(verified.models, entries)
        for item in entries {
            let info = try XCTUnwrap(item.metadata)
            XCTAssertEqual(info.modelInfo.displayName, item.name)
            XCTAssertEqual(info.link.resolveURL.host, "huggingface.co")
            XCTAssertEqual(info.link.revision.count, 40)
            XCTAssertTrue(item.matches(info.link.pinned(toCommit: "main").resolveURL))
        }
        XCTAssertThrowsError(try ReviewedModelCatalog.verify(bytes, key: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation))
        XCTAssertThrowsError(try ReviewedModelCatalog.verify(envelope(entries + entries), key: key))
    }

    func testSignedInputStillNeedsValidMetadata() throws {
        let model = ReviewedModel.bundled[0]
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(model)) as? [String:Any])
        let cases: [String:Any] = [
            "sha256": "wrong", "repository": "wrong/../../repo", "revision": "main", "file": "../x.bin",
            "license": "non-commercial", "size": Int64(4 << 30) + 1
        ]
        for (field, value) in cases {
            var invalid = json
            invalid[field] = value
            let entry = try JSONDecoder().decode(ReviewedModel.self, from: JSONSerialization.data(withJSONObject: invalid))
            XCTAssertThrowsError(try ReviewedModelCatalog.verify(envelope([entry]), key: key), field)
        }
    }

    func testDailyCheckRetainsValidatedCacheOnTamperingOrRollback() async throws {
        let feed = ReviewedModelCatalog()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let models = [ReviewedModel.bundled[1]]
        let date = Date()
        let good = try envelope(models, sequence: 2)
        let first = await feed.refresh(cache: dir, key: key, now: date) { good }
        XCTAssertEqual(first, models)
        let cached = await feed.refresh(cache: dir, key: key, now: date.addingTimeInterval(60)) {
            XCTFail("Second network request on the same day")
            return Data()
        }
        XCTAssertEqual(cached, models)
        let bad = await feed.refresh(cache: dir, key: key, now: date.addingTimeInterval(90_000)) { Data([42]) }
        XCTAssertEqual(bad, models)
        let rollback = try envelope(ReviewedModel.bundled)
        let kept = await feed.refresh(cache: dir, key: key, now: date.addingTimeInterval(180_000)) { rollback }
        XCTAssertEqual(kept, models)
    }

    func testMinimumRuntimeRejectsUnknownAndOldVersions() {
        for version in ["", "1.8.6", "1.9.2", "1.9.3-rc", "1.9", "x1.9.9"] {
            XCTAssertFalse(ReviewedModel.supportsVersion(version))
        }
        for version in ["v1.9.3", "1.9.4_1", "1.10.0", "2.0.0"] {
            XCTAssertTrue(ReviewedModel.supportsVersion(version))
        }
    }
    func testCleanupOnlySelectsSupersededManagedCopiesAfterRegistration() throws {
        let update = try XCTUnwrap(ReviewedModel.bundled.first?.metadata)
        let header = GGMLModelHeader(vocabularySize: 51865, audioContext: 1500, audioState: 1280,
                                     audioHeads: 20, audioLayers: 32, textContext: 448, textState: 1280,
                                     textHeads: 20, textLayers: 4, mels: 128, ftype: 1)
        func record(_ hash: String) -> CustomASRModelRecord {
            var item = CustomASRModelRecord(
                id: CustomASRModelID.make(sha256: hash), displayName: "Model",
                fileName: String(hash.prefix(16)) + ".bin", sizeBytes: update.sizeBytes, sha256: hash,
                source: .huggingFace, sourceURL: update.link.resolveURL.absoluteString,
                header: .init(header), addedAt: Date()
            )
            item.reviewed = true
            return item
        }
        let old = record(String(repeating: "a", count: 64))
        let installed = record(update.sha256)
        var manual = record(String(repeating: "b", count: 64))
        manual.reviewed = nil
        var other = record(String(repeating: "c", count: 64))
        other.sourceURL = ReviewedModel.bundled.last?.metadata?.link.resolveURL.absoluteString
        XCTAssertTrue(ReviewedModel.obsolete(after: update, in: [old]).isEmpty)
        XCTAssertEqual(ReviewedModel.obsolete(after: update, in: [old, manual, other, installed]), [old])
    }
}
