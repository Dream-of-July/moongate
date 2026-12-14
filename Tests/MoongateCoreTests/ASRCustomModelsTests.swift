import Foundation
import XCTest
@testable import Moongate
@testable import MoongateCore

/// Models the person adds from a file. Every model file here is a synthetic 48-byte
/// header plus padding: no real model is read or downloaded.
final class ASRCustomModelsTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("custom-models-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Header

    func testLargeV3AndTurboShapesAreWhisperModels() throws {
        // large-v3: 128 mels, 32 + 32 layers; turbo: 4 text layers; tiny: 80 mels.
        let v3 = try GGMLModelHeader.parse(header(vocab: 51_866, audioState: 1_280, audioLayers: 32, textLayers: 32, mels: 128, ftype: 8))
        XCTAssertEqual(v3.audioLayers, 32)
        XCTAssertEqual(v3.mels, 128)
        XCTAssertEqual(v3.ftype, 8)
        let turbo = try GGMLModelHeader.parse(header(vocab: 51_866, audioState: 1_280, audioLayers: 32, textLayers: 4, mels: 128))
        XCTAssertEqual(turbo.textLayers, 4)
        XCTAssertNoThrow(try GGMLModelHeader.parse(header(vocab: 51_865, audioState: 384, audioLayers: 4, textLayers: 4, mels: 80)))
        // A k-quant ftype (15) the older files never use still passes: it is only recorded.
        XCTAssertEqual(try GGMLModelHeader.parse(header(ftype: 15)).ftype, 15)
    }

    func testFilesThatAreNotWhisperModelsAreTurnedAway() throws {
        var gguf = header()
        gguf.replaceSubrange(0..<4, with: Array("GGUF".utf8))
        var wrongMagic = header()
        wrongMagic[0] = 0x00
        let cases: [(String, Data)] = [
            ("GGUF", gguf),
            ("wrong magic", wrongMagic),
            ("cut short", header().prefix(47)),
            ("empty", Data()),
            ("audio context", header(audioContext: 3_000)),
            ("text context", header(textContext: 512)),
            ("mels", header(mels: 100)),
            ("no audio layers", header(audioLayers: 0)),
            ("too many text layers", header(textLayers: 65)),
            ("small vocabulary", header(vocab: 49_999)),
            ("large vocabulary", header(vocab: 60_001)),
        ]
        for (name, data) in cases {
            XCTAssertThrowsError(try GGMLModelHeader.parse(data), name) { error in
                XCTAssertEqual(error as? CustomASRModelError, .notAModel, name)
            }
        }
        // The magic as it sits on disk.
        XCTAssertEqual(Array(header().prefix(4)), [0x6c, 0x6d, 0x67, 0x67])
    }

    // MARK: - Adding a file

    func testAddingAFileCopiesItUnderItsChecksumAndListsIt() throws {
        let source = try writeModel(named: "kotoba-test-q5_0.bin", payloadBytes: 4_000)
        let models = directory.appendingPathComponent("models", isDirectory: true)
        let added = Date(timeIntervalSince1970: 1_800_000_000)

        let record = try CustomASRModelImporter.importFile(at: source, modelsDirectory: models, minimumFileSize: 48, now: added)

        let digest = try ASRModelStore.sha256(of: source)
        XCTAssertEqual(record.id, "custom:" + digest.prefix(16))
        XCTAssertEqual(record.fileName, digest.prefix(16) + ".bin")
        XCTAssertEqual(record.displayName, "kotoba-test-q5_0")
        XCTAssertEqual(record.sha256, digest)
        XCTAssertEqual(record.source, .file)
        XCTAssertNil(record.sourceURL)
        XCTAssertEqual(record.header.mels, 128)
        XCTAssertEqual(record.addedAt, added)

        let copied = models.appendingPathComponent("custom/\(record.fileName)")
        XCTAssertEqual(try Data(contentsOf: copied), try Data(contentsOf: source))
        let index = try String(contentsOf: models.appendingPathComponent("custom/index.json"), encoding: .utf8)
        XCTAssertFalse(index.contains(directory.path), "the original location is never kept")
        XCTAssertFalse(index.contains(source.lastPathComponent))

        let library = ASRModelLibrary.withAddedModels(directoryURL: models)
        XCTAssertEqual(library.custom.map(\.id), [record.id])
        XCTAssertEqual(library.installedPath(id: record.id), copied.path, "the copy is verified")
        XCTAssertNil(WhisperDTWPreset.preset(forModelID: record.id))

        // The same file again: nothing copied, the same model.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: copied.path)
        let before = try FileManager.default.attributesOfItem(atPath: copied.path)[.modificationDate] as? Date
        let again = try CustomASRModelImporter.importFile(at: source, modelsDirectory: models, minimumFileSize: 48)
        XCTAssertEqual(again, record)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: copied.path)[.modificationDate] as? Date, before)
        XCTAssertEqual(CustomASRModelRegistry(directoryURL: models.appendingPathComponent("custom")).load().count, 1)
    }

    func testAFileThatIsNotAModelOrTheWrongSizeIsNotAdded() throws {
        let models = directory.appendingPathComponent("models", isDirectory: true)
        let notModel = directory.appendingPathComponent("notes.bin")
        try Data(repeating: 0x41, count: 4_000).write(to: notModel)
        XCTAssertThrowsError(try CustomASRModelImporter.importFile(at: notModel, modelsDirectory: models, minimumFileSize: 48)) {
            XCTAssertEqual($0 as? CustomASRModelError, .notAModel)
        }
        let small = try writeModel(named: "small.bin", payloadBytes: 10)
        XCTAssertThrowsError(try CustomASRModelImporter.importFile(at: small, modelsDirectory: models)) {
            XCTAssertEqual($0 as? CustomASRModelError, .tooSmall, "10 MB at least by default")
        }
        XCTAssertThrowsError(try CustomASRModelImporter.checkSize(CustomASRModelImporter.maximumFileSize + 1, minimum: 48)) {
            XCTAssertEqual($0 as? CustomASRModelError, .tooLarge)
        }
        XCTAssertThrowsError(try CustomASRModelImporter.importFile(
            at: directory.appendingPathComponent("missing.bin"), modelsDirectory: models, minimumFileSize: 48
        )) {
            XCTAssertEqual($0 as? CustomASRModelError, .unreadable)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: models.appendingPathComponent("custom/index.json").path))

        XCTAssertEqual(SettingsView.importMessageKey(for: CustomASRModelError.notAModel), L.Models.importNotModel)
        XCTAssertEqual(SettingsView.importMessageKey(for: CustomASRModelError.tooLarge), L.Models.importNotModel)
        XCTAssertEqual(SettingsView.importMessageKey(for: CustomASRModelError.insufficientSpace), L.Models.importNoSpace)
        XCTAssertEqual(SettingsView.importMessageKey(for: URLError(.cancelled)), L.Models.importFailed)
    }

    func testDeletingAnAddedModelRemovesItsFileAndItsEntry() throws {
        let models = directory.appendingPathComponent("models", isDirectory: true)
        let first = try CustomASRModelImporter.importFile(
            at: writeModel(named: "first.bin", payloadBytes: 1_000), modelsDirectory: models, minimumFileSize: 48
        )
        let second = try CustomASRModelImporter.importFile(
            at: writeModel(named: "second.bin", payloadBytes: 2_000), modelsDirectory: models, minimumFileSize: 48
        )
        let library = ASRModelLibrary.withAddedModels(directoryURL: models)
        XCTAssertEqual(library.custom.map(\.id), [first.id, second.id])

        try library.delete(id: first.id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: models.appendingPathComponent("custom/\(first.fileName)").path))
        let after = ASRModelLibrary.withAddedModels(directoryURL: models)
        XCTAssertEqual(after.custom.map(\.id), [second.id])
        XCTAssertNotNil(after.installedPath(id: second.id))
    }

    // MARK: - Running an added model

    func testAnAddedModelResolvesToItsVerifiedFile() throws {
        let support = directory.appendingPathComponent("support", isDirectory: true)
        let models = support.appendingPathComponent("asr/models", isDirectory: true)
        let record = try CustomASRModelImporter.importFile(
            at: writeModel(named: "fine-tune.bin", payloadBytes: 1_500), modelsDirectory: models, minimumFileSize: 48
        )
        let file = models.appendingPathComponent("custom/\(record.fileName)")
        let store = ASRModelStore(directoryURL: models, availableCapacityProvider: { _ in 1 << 30 })

        XCTAssertEqual(
            QueuedProcessingConfiguration.managedModelPath(id: record.id, manifest: .recommendedWhisperCpp, store: store),
            file.path
        )
        XCTAssertNil(QueuedProcessingConfiguration.managedModelPath(id: "custom:ffffffffffffffff", manifest: .recommendedWhisperCpp, store: store))

        XCTAssertTrue(LocalASRGeneratorFactory.isReadyModel(modelID: record.id, modelURL: file, supportDirectoryURL: support))
        XCTAssertFalse(
            LocalASRGeneratorFactory.isReadyModel(modelID: record.id, modelURL: support.appendingPathComponent("elsewhere.bin"), supportDirectoryURL: support),
            "an added model runs only from its own file"
        )
        // Ids nothing lists keep working as before (a file chosen by hand).
        XCTAssertTrue(LocalASRGeneratorFactory.isReadyModel(modelID: "custom:test", modelURL: file, supportDirectoryURL: support))

        // A changed file no longer matches its checksum.
        try Data(repeating: 7, count: 10).write(to: file, options: .atomic)
        XCTAssertFalse(LocalASRGeneratorFactory.isReadyModel(modelID: record.id, modelURL: file, supportDirectoryURL: support))
    }

    func testAddedModelNamesAreReadAgainOnlyWhenTheListChanges() throws {
        let models = directory.appendingPathComponent("models", isDirectory: true)
        let names = AddedRecognitionModels()
        XCTAssertTrue(names.current(modelsDirectory: models).isEmpty)
        let record = try CustomASRModelImporter.importFile(
            at: writeModel(named: "named.bin", payloadBytes: 1_000), modelsDirectory: models, minimumFileSize: 48
        )
        XCTAssertEqual(names.current(modelsDirectory: models).map(\.displayName), ["named"])
        let t: (String) -> String = { LocalizedStrings.string($0, language: .en) }
        XCTAssertEqual(
            RecognitionModelPresentation.displayName(forModelID: record.id, custom: names.current(modelsDirectory: models), t),
            "named"
        )
    }

    // MARK: - Fixtures

    private func header(
        vocab: Int32 = 51_866,
        audioContext: Int32 = 1_500,
        audioState: Int32 = 1_280,
        audioHeads: Int32 = 20,
        audioLayers: Int32 = 32,
        textContext: Int32 = 448,
        textState: Int32 = 1_280,
        textHeads: Int32 = 20,
        textLayers: Int32 = 32,
        mels: Int32 = 128,
        ftype: Int32 = 8
    ) -> Data {
        var data = Data()
        func append(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(0x6767_6d6c)
        for value in [vocab, audioContext, audioState, audioHeads, audioLayers, textContext, textState, textHeads, textLayers, mels, ftype] {
            append(UInt32(bitPattern: value))
        }
        return data
    }

    private func writeModel(named name: String, payloadBytes: Int) throws -> URL {
        let url = directory.appendingPathComponent(name)
        var data = header()
        data.append(Data((0..<payloadBytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ name.count) }))
        try data.write(to: url)
        return url
    }
}
