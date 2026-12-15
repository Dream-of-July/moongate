import Foundation
import XCTest
@testable import Moongate
@testable import MoongateCore

/// Turning on recognition on this Mac for the first time: when the model list is offered,
/// what is picked in it, and which model ends up in use.
final class RecognitionFirstModelTests: XCTestCase {
    private let gb: UInt64 = 1 << 30
    private let models = URL(fileURLWithPath: "/models", isDirectory: true)

    // MARK: - A model already on this Mac: no list

    func testAModelAlreadyOnThisMacIsUsedWithoutAsking() throws {
        let tiny = try info("whisper.cpp:tiny-q5_1", size: 32, memory: 256)
        let small = try info("whisper.cpp:small-q5_1", size: 190, memory: 1_024)
        let turbo = try info("whisper.cpp:large-v3-turbo-q5_0", size: 574, memory: 3_072)
        let full = try info("whisper.cpp:large-v3", size: 3_095, memory: 5_120)

        func order(_ onDisk: [ASRModelInfo], recommended: String, memory: UInt64) -> [String] {
            RecognitionFirstModel.adoptionOrder(
                onDisk: onDisk, recommendedID: recommended, physicalMemoryBytes: memory
            ).map(\.id)
        }

        XCTAssertEqual(order([], recommended: small.id, memory: 16 * gb), [], "nothing there: the list is offered")
        XCTAssertEqual(
            order([tiny, small, turbo], recommended: small.id, memory: 16 * gb).first, small.id,
            "the recommended one first"
        )
        XCTAssertEqual(
            order([tiny, turbo], recommended: small.id, memory: 16 * gb), [turbo.id, tiny.id],
            "then the largest that fits"
        )
        XCTAssertEqual(
            order([full, turbo], recommended: small.id, memory: 4 * gb), [turbo.id, full.id],
            "neither fits well: smallest first"
        )
        // 8 GB: the full Large v3 (5 GB) is tight, the Turbo fits.
        XCTAssertEqual(order([tiny, full, turbo], recommended: small.id, memory: 8 * gb), [turbo.id, tiny.id, full.id])
    }

    func testAnAddedModelOnThisMacIsSizedByItsFile() throws {
        // An added model carries no memory figure: estimated from its file (3 GB → tight on 4 GB).
        let added = try info("custom:0123456789abcdef", size: 3_000, memory: 0)
        let base = try info("whisper.cpp:base-q5_1", size: 60, memory: 512)
        let order = RecognitionFirstModel.adoptionOrder(
            onDisk: [added, base], customIDs: [added.id],
            recommendedID: "whisper.cpp:small-q5_1", physicalMemoryBytes: 4 * gb
        ).map(\.id)
        XCTAssertEqual(order, [base.id, added.id])
    }

    // MARK: - The list: what is picked when it opens

    func testTheListOpensOnTheRecommendedModel() throws {
        let rows = try builtInRows(memory: 16 * gb, recommended: "whisper.cpp:small-q5_1")
        XCTAssertEqual(RecognitionFirstModel.initialSelection(rows), "whisper.cpp:small-q5_1")
    }

    func testWithNoRoomForTheRecommendedModelTheSmallestThatFitsIsPicked() throws {
        let rows = try builtInRows(
            memory: 16 * gb, recommended: "whisper.cpp:small-q5_1",
            noRoom: ["whisper.cpp:small-q5_1", "whisper.cpp:medium-q5_0"]
        )
        XCTAssertEqual(RecognitionFirstModel.initialSelection(rows), "whisper.cpp:tiny-q5_1")
        let small = try XCTUnwrap(rows.first { $0.id == "whisper.cpp:small-q5_1" })
        XCTAssertFalse(RecognitionFirstModel.canDownload(small), "a model with no room for it cannot be picked")
    }

    func testWithNoRoomForAnyModelNothingIsPicked() throws {
        let all = RecognitionModelPresentation.builtIn.map(\.id)
        let rows = try builtInRows(memory: 16 * gb, recommended: "whisper.cpp:small-q5_1", noRoom: Set(all))
        XCTAssertFalse(rows.isEmpty)
        XCTAssertNil(RecognitionFirstModel.initialSelection(rows), "Download stays dimmed")
    }

    func testTheRecommendedModelIsNotPickedWhenThisMacIsShortOfMemoryForIt() throws {
        // 2 GB: Large v3 Turbo needs 3 GB, so it is not marked recommended; the smallest that fits is picked.
        let rows = try builtInRows(memory: 2 * gb, recommended: "whisper.cpp:large-v3-turbo-q5_0")
        XCTAssertEqual(RecognitionFirstModel.initialSelection(rows), "whisper.cpp:tiny-q5_1")
    }

    func testThePersonsPickSurvivesTheListBeingReadAgain() throws {
        let rows = try builtInRows(memory: 16 * gb, recommended: "whisper.cpp:small-q5_1")
        // After a cancelled download the list is read again: the pick stays.
        XCTAssertEqual(
            RecognitionFirstModel.selection(keeping: "whisper.cpp:medium-q5_0", in: rows),
            "whisper.cpp:medium-q5_0"
        )
        XCTAssertEqual(RecognitionFirstModel.selection(keeping: nil, in: rows), "whisper.cpp:small-q5_1")
        // The pick no longer fits on the disk: back to the default.
        let tight = try builtInRows(memory: 16 * gb, recommended: "whisper.cpp:small-q5_1", noRoom: ["whisper.cpp:medium-q5_0"])
        XCTAssertEqual(RecognitionFirstModel.selection(keeping: "whisper.cpp:medium-q5_0", in: tight), "whisper.cpp:small-q5_1")
    }

    // MARK: - After the download

    func testThePickedModelBecomesTheOneInUse() {
        let outcome = LocalRecognitionModelDownload.Outcome(
            modelID: "whisper.cpp:medium-q5_0", installedPath: "/models/ggml-medium-q5_0.bin"
        )
        var settings = AppSettings()
        settings.subtitleRecognitionMode = .automatic
        settings.localASREnabled = false
        settings.localASRModelID = ""

        let ready = RecognitionFirstModel.settings(settings, afterDownload: outcome, targetMode: .alwaysLocal)
        XCTAssertEqual(ready.localASRModelID, "whisper.cpp:medium-q5_0", "not the recommended one: the one picked")
        XCTAssertEqual(ready.localASRModelPath, outcome.installedPath)
        XCTAssertTrue(ready.localASREnabled)
        XCTAssertEqual(ready.subtitleRecognitionMode, .alwaysLocal)

        // Without the recognition program the mode is left as it was.
        let waiting = RecognitionFirstModel.settings(settings, afterDownload: outcome, targetMode: nil)
        XCTAssertEqual(waiting.localASRModelID, outcome.modelID)
        XCTAssertEqual(waiting.subtitleRecognitionMode, .automatic)
    }

    func testBothSetupSheetsDownloadThePickedModelNotTheRecommendedOne() throws {
        let settings = try source("SettingsView.swift")
        XCTAssertTrue(settings.contains("onInstall: { installLocalRecognitionModel(id: $0, origin: .capabilitySetup) }"))
        XCTAssertFalse(settings.contains("onInstall: installRecommendedLocalRecognitionModel"))
        let task = try source("LocalRecognitionTaskSetup.swift")
        XCTAssertTrue(task.contains("onInstall: { start(modelID: $0) }"))
        // Both use a model already there before offering the list.
        XCTAssertTrue(task.contains("LocalRecognitionReadiness.installedModelToAdopt(storeURL: storeURL)"))
        XCTAssertTrue(try source("SettingsSubtitlesPane.swift").contains("LocalRecognitionReadiness.installedModelToAdopt("))
        // Both apply a finished download the same way.
        XCTAssertTrue(try source("SettingsSubtitlesPane.swift").contains("RecognitionFirstModel.settings("))
    }

    // MARK: - Fixtures

    private func builtInRows(
        memory: UInt64,
        recommended: String,
        noRoom: Set<String> = []
    ) throws -> [RecognitionModelRow] {
        let entries = ASRModelManifest.recommendedWhisperCpp.models.map { model in
            ASRModelCatalogEntry(model: model, status: ASRModelStatus(
                modelID: model.id,
                state: noRoom.contains(model.id) ? .insufficientDiskSpace : .notInstalled,
                installedURL: models.appendingPathComponent(model.fileName),
                expectedSha256: model.sha256,
                sizeBytes: model.sizeBytes
            ))
        }
        let rows = RecognitionModelRow.builtInRows(
            entries: entries, recommendedID: recommended, physicalMemoryBytes: memory,
            t: { $0 }, formatSize: { "\($0)" }
        )
        XCTAssertFalse(rows.isEmpty)
        return rows
    }

    private func info(_ id: String, size: Int64, memory: Int) throws -> ASRModelInfo {
        try ASRModelInfo(
            id: id, displayName: id, fileName: "\(id.replacingOccurrences(of: ":", with: "-")).bin",
            downloadURL: XCTUnwrap(URL(string: "https://huggingface.co/x/y/resolve/main/m.bin")),
            sizeBytes: size * 1_000_000, sha256: String(repeating: "a", count: 64), memoryRequiredMB: memory,
            license: "MIT", sourceDescription: "fixture"
        )
    }

    private func source(_ name: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Moongate/\(name)"))
    }
}
