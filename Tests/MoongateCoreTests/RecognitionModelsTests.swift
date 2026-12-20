import Foundation
import XCTest
@testable import Moongate
@testable import MoongateCore

/// Choosing, downloading and deleting recognition models (Settings › Recognition).
@MainActor
final class RecognitionModelsTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("recognition-models-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testReviewedSwitchPersistsOnlySelectionAndKeepsOldModelAndOtherPreferences() throws {
        let preferences = directory.appendingPathComponent("settings.json")
        let oldModel = directory.appendingPathComponent("old.bin")
        let newModel = directory.appendingPathComponent("new.bin")
        try Data([0]).write(to: oldModel)
        try Data([1]).write(to: newModel)
        var current = AppSettings()
        current.localASRModelID = "old"
        current.localASRModelPath = oldModel.path
        current.localASREnabled = true
        current.translationModel = "keep-existing"
        try current.saveExcludingCredentials(supportDirectory: directory, settingsFileURL: preferences)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: preferences)) as? [String: Any])
        json["futurePreference"] = "preserved"
        try JSONSerialization.data(withJSONObject: json).write(to: preferences)
        #if !os(Windows)
        // The reviewed switch must install the staging mode, not inherit a
        // legacy file's broader mode and then depend on a post-commit chmod.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: preferences.path)
        #endif

        current.aiAuthToken = "memory-only synthetic test token"
        let changed = try current.committingReviewedASRSelection(
            modelID: "new", modelPath: newModel.path, supportDirectory: directory, settingsFileURL: preferences
        )

        let written = try Data(contentsOf: preferences)
        let persisted = try JSONDecoder().decode(AppSettings.self, from: written)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: written) as? [String: Any])
        XCTAssertEqual(persisted.localASRModelID, "new")
        XCTAssertEqual(persisted.localASRModelPath, newModel.path)
        XCTAssertEqual(persisted.translationModel, "keep-existing")
        XCTAssertEqual(object["futurePreference"] as? String, "preserved")
        XCTAssertEqual(changed.aiAuthToken, current.aiAuthToken)
        XCTAssertTrue(persisted.credentialValues.isEmpty)
        XCTAssertEqual(try Data(contentsOf: oldModel), Data([0]))
        #if !os(Windows)
        let attributes = try FileManager.default.attributesOfItem(atPath: preferences.path)
        let mode = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o777, 0o600)
        #endif
    }

    func testReviewedSwitchDoesNotCommitMissingStaleLegacyOrRejectedWrites() throws {
        let preferences = directory.appendingPathComponent("settings.json")
        var current = AppSettings()
        current.localASRModelID = "old"
        current.localASRModelPath = "/fixture/old.bin"
        current.localASREnabled = true
        XCTAssertThrowsError(try current.committingReviewedASRSelection(
            modelID: "new", modelPath: "/fixture/new.bin", supportDirectory: directory, settingsFileURL: preferences
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: preferences.path))
        var platform = current
        platform.subtitleRecognitionMode = .platformOnly
        XCTAssertEqual(try platform.committingReviewedASRSelection(
            modelID: "new", modelPath: "/fixture/new.bin", supportDirectory: directory, settingsFileURL: preferences
        ), platform)

        try current.saveExcludingCredentials(supportDirectory: directory, settingsFileURL: preferences)
        let safe = try Data(contentsOf: preferences)
        XCTAssertThrowsError(try current.committingReviewedASRSelection(
            modelID: "new", modelPath: "/fixture/new.bin", supportDirectory: directory, settingsFileURL: preferences,
            write: { _, _, _ in throw CocoaError(.fileWriteNoPermission) }
        ))
        XCTAssertEqual(try Data(contentsOf: preferences), safe)
        XCTAssertEqual(current.localASRModelID, "old")

        var stale = current
        stale.localASRModelID = "other selection"
        XCTAssertThrowsError(try stale.committingReviewedASRSelection(
            modelID: "new", modelPath: "/fixture/new.bin", supportDirectory: directory, settingsFileURL: preferences
        ))
        XCTAssertEqual(try Data(contentsOf: preferences), safe)

        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: safe) as? [String: Any])
        legacy["aiAuthToken"] = "legacy synthetic fixture"
        let legacyBytes = try JSONSerialization.data(withJSONObject: legacy)
        try legacyBytes.write(to: preferences)
        XCTAssertThrowsError(try current.committingReviewedASRSelection(
            modelID: "new", modelPath: "/fixture/new.bin", supportDirectory: directory, settingsFileURL: preferences
        ))
        XCTAssertEqual(try Data(contentsOf: preferences), legacyBytes)
    }

    // MARK: - The merged list

    func testAnIdListedTwiceKeepsItsFirstEntryInsteadOfStoppingTheApp() throws {
        let tiny = try model("whisper.cpp:tiny-q5_1", file: "ggml-tiny-q5_1.bin")
        let impostor = try model("whisper.cpp:tiny-q5_1", file: "ggml-impostor.bin")
        let added = try model("custom:0123456789abcdef", file: "0123456789abcdef.bin")
        let addedTwice = try model("custom:0123456789abcdef", file: "other.bin")
        let notCustom = try model("whisper.cpp:sneaky", file: "sneaky.bin")

        let library = ASRModelLibrary(
            directoryURL: directory,
            builtIn: ASRModelManifest(models: [tiny, impostor]),
            custom: [added, addedTwice, notCustom, tiny],
            availableCapacityProvider: { _ in 1 << 30 }
        )

        XCTAssertEqual(library.models.map(\.fileName), ["ggml-tiny-q5_1.bin", "0123456789abcdef.bin"])
        XCTAssertEqual(library.entries().map(\.id), ["whisper.cpp:tiny-q5_1", "custom:0123456789abcdef"])
        XCTAssertEqual(library.store(for: added).directoryURL, directory.appendingPathComponent("custom", isDirectory: true))
        XCTAssertEqual(library.store(for: tiny).directoryURL, directory)

        // The catalog and installer no longer trap on a duplicate id either.
        let duplicated = ASRModelManifest(models: [tiny, impostor])
        let store = ASRModelStore(directoryURL: directory, availableCapacityProvider: { _ in 1 << 30 })
        XCTAssertEqual(try ASRModelCatalog(manifest: duplicated, store: store).entries.count, 2)
        _ = ASRModelInstaller(manifest: duplicated, store: store)
    }

    func testInstalledModelsResolveDeleteAndCountTheirSize() throws {
        let payload = Data("model bytes".utf8)
        let sha = try sha256(payload)
        let small = try model("whisper.cpp:small-q5_1", file: "ggml-small-q5_1.bin", size: Int64(payload.count), sha: sha)
        let added = try model("custom:aaaaaaaaaaaaaaaa", file: "aaaaaaaaaaaaaaaa.bin", size: Int64(payload.count), sha: sha)
        let missing = try model("whisper.cpp:base-q5_1", file: "ggml-base-q5_1.bin")
        let library = ASRModelLibrary(
            directoryURL: directory,
            builtIn: ASRModelManifest(models: [small, missing]),
            custom: [added],
            availableCapacityProvider: { _ in 1 << 30 }
        )
        try FileManager.default.createDirectory(at: library.customDirectoryURL, withIntermediateDirectories: true)
        try payload.write(to: library.builtInStore.installedURL(for: small))
        try payload.write(to: library.customStore.installedURL(for: added))
        // A partial download is not a model and takes no part in the total.
        try Data(repeating: 0, count: 1_000).write(to: library.builtInStore.stagedURL(for: missing))

        XCTAssertEqual(library.installedPath(id: small.id), directory.appendingPathComponent("ggml-small-q5_1.bin").path)
        XCTAssertEqual(library.installedPath(id: added.id), library.customDirectoryURL.appendingPathComponent("aaaaaaaaaaaaaaaa.bin").path)
        XCTAssertNil(library.installedPath(id: missing.id))
        XCTAssertNil(library.installedPath(id: "whisper.cpp:unknown"))
        XCTAssertEqual(library.installedBytes(), Int64(payload.count * 2))

        try library.deleteFile(id: small.id)
        XCTAssertNil(library.installedPath(id: small.id))
        XCTAssertEqual(library.installedBytes(), Int64(payload.count))
        XCTAssertThrowsError(try library.deleteFile(id: "whisper.cpp:unknown"))
    }

    /// Half-done downloads are hidden files no row may point at any more (a link whose
    /// download failed and was dismissed). They are counted, so Delete All is offered.
    func testHalfDoneDownloadsAreCountedWhicheverModelTheyWereFor() throws {
        let missing = try model("whisper.cpp:base-q5_1", file: "ggml-base-q5_1.bin")
        let library = ASRModelLibrary(
            directoryURL: directory,
            builtIn: ASRModelManifest(models: [missing]),
            availableCapacityProvider: { _ in 1 << 30 }
        )
        XCTAssertEqual(library.partialDownloadBytes(), 0)
        try FileManager.default.createDirectory(at: library.customDirectoryURL, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 1_000).write(to: library.builtInStore.stagedURL(for: missing))
        // A link download nothing lists any more.
        try Data(repeating: 0, count: 300).write(to: library.customDirectoryURL.appendingPathComponent(".gone.bin.download"))
        // Not partial downloads: a model file and the resume note.
        try Data(repeating: 0, count: 50).write(to: directory.appendingPathComponent("ggml-other.bin"))
        try Data("{}".utf8).write(to: directory.appendingPathComponent(".ggml-base-q5_1.bin.download.resume"))

        XCTAssertEqual(library.partialDownloadBytes(), 1_300)
        XCTAssertEqual(library.installedBytes(), 0)

        let page = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/SettingsRecognitionPane.swift"))
        XCTAssertTrue(page.contains("snapshot.installedBytes + snapshot.partialDownloadBytes > 0"))
        let storage = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/SettingsStoragePane.swift"))
        XCTAssertTrue(storage.contains("Self.directorySize(modelsDir, includingHiddenFiles: true)"))
    }

    /// Delete All removes the folder a running download writes into; it waits for Cancel.
    /// A model an earlier download left half done says its Download continues.
    func testDeleteAllWaitsForARunningDownloadAndAHalfDoneModelSaysItContinues() throws {
        let page = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/SettingsRecognitionPane.swift"))
        let section = try XCTUnwrap(body(of: "private var deleteAllRecognitionModelsSection", in: page))
        XCTAssertTrue(section.contains(".disabled(localRecognitionDownload.isRunning)"))
        XCTAssertTrue(page.contains("store.resumableBytes(for: entry.model)"))
        let control = try XCTUnwrap(body(of: "private func recognitionModelControl", in: page))
        XCTAssertTrue(control.contains("L.Models.resumeDownload"))
    }

    /// Asking the volume for free space takes several milliseconds, and Settings asks while
    /// it draws every pane on each tab switch, keystroke and download step.
    func testFreeSpaceIsAskedForOnlyWhenItDecidesSomethingAndOnceForAWholeList() throws {
        let payload = Data("model bytes".utf8)
        let sha = try sha256(payload)
        let installed = try model("whisper.cpp:small-q5_1", file: "ggml-small-q5_1.bin", size: Int64(payload.count), sha: sha)
        let missing = try (1...4).map { try model("whisper.cpp:m\($0)", file: "m\($0).bin") }
        let added = try model("custom:bbbbbbbbbbbbbbbb", file: "bbbbbbbbbbbbbbbb.bin")
        let asked = FreeSpaceQuestions()
        let provider: @Sendable (URL) throws -> Int64? = { _ in
            asked.count += 1
            return 1 << 30
        }
        let store = ASRModelStore(directoryURL: directory, availableCapacityProvider: provider)
        try payload.write(to: store.installedURL(for: installed))

        XCTAssertEqual(try store.status(for: installed).state, .installed)
        XCTAssertEqual(asked.count, 0, "an installed model's state does not depend on free space")
        XCTAssertEqual(try store.status(for: missing[0]).state, .notInstalled)
        XCTAssertEqual(asked.count, 1)

        asked.count = 0
        let catalog = try ASRModelCatalog(manifest: ASRModelManifest(models: [installed] + missing), store: store)
        XCTAssertEqual(catalog.entries.filter(\.isInstalled).map(\.id), [installed.id])
        XCTAssertEqual(asked.count, 1, "a whole list asks once")

        asked.count = 0
        let library = ASRModelLibrary(
            directoryURL: directory,
            builtIn: ASRModelManifest(models: [installed] + missing),
            custom: [added],
            availableCapacityProvider: provider
        )
        XCTAssertEqual(library.entries().count, 6)
        XCTAssertEqual(asked.count, 2, "once for the built-in models' folder, once for the added ones'")

        // Too little room still says so for a model that is not there yet.
        let tight = ASRModelStore(directoryURL: directory, availableCapacityProvider: { _ in 1 })
        XCTAssertEqual(try tight.readingFreeSpaceOnce().status(for: missing[0]).state, .insufficientDiskSpace)
        XCTAssertEqual(try tight.status(for: installed).state, .installed)
    }

    func testTheSubtitlesPaneChecksOnlyTheModelInUseWhileItDraws() throws {
        let subtitles = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/SettingsSubtitlesPane.swift"))
        // Settings and the main window's setup sheet share one readiness check.
        let readiness = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/LocalRecognitionTaskSetup.swift"))
        let selected = try XCTUnwrap(body(of: "static func selectedCatalogModel", in: readiness))
        XCTAssertTrue(try XCTUnwrap(body(of: "static func modelReady", in: readiness)).contains("selectedCatalogModel("))
        XCTAssertTrue(try XCTUnwrap(body(of: "var localASRModelReady", in: subtitles)).contains("LocalRecognitionReadiness.modelReady"))
        XCTAssertFalse(selected.contains("unsortedLocalASRModelCatalogEntries"), "not the whole list on every redraw")
        XCTAssertFalse(selected.contains("ASRModelCatalog("))
        let name = try XCTUnwrap(body(of: "var currentRecognitionModelName", in: subtitles))
        XCTAssertTrue(name.contains("AddedRecognitionModels.shared.current"), "an added model is named before the list loads")
    }

    func testADimmedDeleteSaysWhyAndADeleteATaskOvertookSaysSo() throws {
        let page = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/SettingsRecognitionPane.swift"))
        let actions = try XCTUnwrap(body(of: "private func recognitionModelActions", in: page))
        XCTAssertTrue(actions.contains("Text(localizer.t(L.Models.inUseByTask))"), "menus show no tooltips")
        let delete = try XCTUnwrap(body(of: "func deleteLocalRecognitionModel", in: page))
        // Said in the model list's own section, not in the window's notice bar (spec 2.24).
        XCTAssertTrue(delete.contains("recognitionModelProblem = localizer.t(L.Models.inUseByTask)"), "not a silent no-op")
        XCTAssertFalse(page.contains("model.settingsNotice ="))
    }

    // MARK: - Which tasks use a model

    func testAModelIsInUseByEveryUnfinishedTaskThatWouldRunItsFile() throws {
        let queue = QueueManager(engine: UnusedEngine())
        let modelPath = directory.appendingPathComponent("ggml-small-q5_1.bin").path
        var settings = AppSettings(localASREnabled: true)
        settings.localASRModelPath = modelPath
        let id = queue.enqueue(
            info: videoInfo(), request: request(localTrack: true), chineseMode: .off,
            settings: settings, startImmediately: false
        )
        let waiting = try XCTUnwrap(queue.items.first { $0.id == id })

        func with(_ change: (inout PipelineRunner.PipelineItem) -> Void) -> PipelineRunner.PipelineItem {
            var copy = waiting
            change(&copy)
            return copy
        }
        let failed = with { $0.stage = .failed("network") }
        let paused = with { $0.isPaused = true }
        let running = with { $0.stage = .downloading }
        let done = with { $0.stage = .done }
        let doneWithoutSubtitles = with {
            $0.stage = .done
            $0.partialFailure = true
        }
        let cancelled = with { $0.stage = .cancelled }
        let cancelling = with { $0.stage = .cancelling }
        let otherFile = with { $0.settings.localASRModelPath = modelPath + ".other" }
        let recognitionOff = with { $0.settings.localASREnabled = false }
        let sameFileSpelledDifferently = with {
            $0.settings.localASRModelPath = directory.appendingPathComponent("sub/../ggml-small-q5_1.bin").path + "/"
        }
        let videoOnlyID = queue.enqueue(
            info: videoInfo(id: "models-video-only"), request: request(localTrack: false), chineseMode: .off,
            settings: settings, startImmediately: false
        )
        let videoOnly = try XCTUnwrap(queue.items.first { $0.id == videoOnlyID })

        let items = [waiting, failed, paused, running, done, cancelled, cancelling, otherFile,
                     recognitionOff, sameFileSpelledDifferently, videoOnly, doneWithoutSubtitles]
        let using = ASRModelUsage.tasks(using: modelPath, in: items)
        XCTAssertEqual(
            using.count, 6,
            "waiting, failed, paused, running, the same file under another spelling, and a finished task offering to retry its subtitles"
        )
        XCTAssertTrue(ASRModelUsage.tasks(using: "", in: items).isEmpty)
        XCTAssertTrue(ASRModelUsage.tasks(using: modelPath, in: [done, cancelled, otherFile, recognitionOff, videoOnly]).isEmpty)

        // Deleting the whole folder asks the same question for every file in it.
        XCTAssertEqual(ASRModelUsage.tasks(usingModelsIn: directory, in: items).count, 7, "the other file is in the folder too")
        XCTAssertTrue(ASRModelUsage.tasks(usingModelsIn: directory.appendingPathComponent("custom"), in: items).isEmpty)
    }

    // MARK: - Downloads from the list

    func testADownloadFromTheListNeverChangesHowSubtitlesAreMade() {
        let outcome = LocalRecognitionModelDownload.Outcome(modelID: "whisper.cpp:large-v3-q5_0", installedPath: "/models/ggml-large-v3-q5_0.bin")
        var platformOnly = AppSettings()
        platformOnly.subtitleRecognitionMode = .platformOnly
        platformOnly.localASREnabled = false
        platformOnly.localASRModelID = "whisper.cpp:small-q5_1"
        XCTAssertEqual(RecognitionModelChoice.settings(platformOnly, afterModelListDownload: outcome), platformOnly)

        for mode in [SubtitleRecognitionMode.automatic, .alwaysLocal] {
            var settings = AppSettings()
            settings.subtitleRecognitionMode = mode
            settings.localASREnabled = false
            let updated = RecognitionModelChoice.settings(settings, afterModelListDownload: outcome)
            XCTAssertEqual(updated.subtitleRecognitionMode, mode)
            XCTAssertEqual(updated.localASRModelID, outcome.modelID)
            XCTAssertEqual(updated.localASRModelPath, outcome.installedPath)
            XCTAssertTrue(updated.localASREnabled)
        }
    }

    func testRetryAsksForTheModelWhoseDownloadFailed() async throws {
        let download = LocalRecognitionModelDownload()
        let request = LocalRecognitionModelDownload.Request(capabilityRequest: nil, targetMode: .automatic, origin: .modelList)
        XCTAssertEqual(LocalRecognitionModelDownload.Request(capabilityRequest: nil, targetMode: .automatic).origin, .capabilitySetup)
        download.start(modelID: "whisper.cpp:large-v3", request: request, install: { _, _ in
            throw URLError(.networkConnectionLost)
        }, finishUnattended: { _, _ in })
        XCTAssertEqual(download.modelID, "whisper.cpp:large-v3")
        for _ in 0..<200 where download.phase != .failed {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(download.phase, .failed)
        XCTAssertEqual(download.modelID, "whisper.cpp:large-v3", "kept so Retry asks for the same model")
        XCTAssertEqual(download.request?.origin, .modelList)
        download.acknowledge()
        XCTAssertNil(download.modelID)

        // The Settings code retries what the download kept, not the recommended model.
        let source = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/SettingsSubtitlesPane.swift"))
        let retry = try XCTUnwrap(body(of: "func retryLocalRecognitionInstall", in: source))
        XCTAssertTrue(retry.contains("localRecognitionDownload.modelID"))
        XCTAssertTrue(retry.contains("installLocalRecognitionModel(id: modelID, origin: origin)"))
    }

    /// A queued task asking for recognition while a linked model downloads takes the
    /// result over, but the download is still that link's: shown in the list, retried as it.
    func testATaskAskingForRecognitionDuringALinkDownloadKeepsTheLink() async throws {
        let download = LocalRecognitionModelDownload()
        let metadata = HuggingFaceModelMetadata(
            link: HuggingFaceModelLink(repository: "org/repo", revision: "main", filePath: "model.bin"),
            sizeBytes: 20_000_000,
            sha256: String(repeating: "c", count: 64)
        )
        download.start(
            modelID: metadata.modelID,
            request: .init(capabilityRequest: nil, targetMode: .automatic, origin: .modelList, addedFromLink: metadata),
            install: { _, _ in
                try await Task.sleep(nanoseconds: 30_000_000_000)
                throw CancellationError()
            },
            finishUnattended: { _, _ in }
        )

        download.retarget(.init(capabilityRequest: .defaults, targetMode: .alwaysLocal))

        XCTAssertEqual(download.request?.addedFromLink, metadata)
        XCTAssertEqual(download.request?.origin, .capabilitySetup, "the task's request decides what the result changes")
        XCTAssertEqual(download.modelID, metadata.modelID)
        download.cancel()
        for _ in 0..<200 where download.phase != .idle {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(download.phase, .idle)
    }

    /// Retry on the task's sheet (main window) downloads a linked model from its link, as
    /// Settings does: the built-in installer does not know a `custom:` id.
    func testRetryOnTheTaskSheetDownloadsALinkedModelFromItsLink() throws {
        let source = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/LocalRecognitionTaskSetup.swift"))
        let retry = try XCTUnwrap(body(of: "private func retry()", in: source))
        XCTAssertTrue(retry.contains("download.request?.addedFromLink"))
        XCTAssertTrue(retry.contains("start(modelID: link.modelID, addedFromLink: link)"))
        let start = try XCTUnwrap(body(of: "private func start(modelID: String", in: source))
        XCTAssertTrue(start.contains("HuggingFaceModelImporter.install(link"))
        XCTAssertTrue(start.contains("request.addedFromLink = link"))
    }

    // MARK: - Deleting

    func testDeletingTheModelInUseSwitchesToTheBestOneLeft() throws {
        let gb: UInt64 = 1 << 30
        let entries = try [
            entry("whisper.cpp:tiny-q5_1", size: 32, memory: 256),
            entry("whisper.cpp:small-q5_1", size: 190, memory: 1_024),
            entry("whisper.cpp:large-v3-turbo-q5_0", size: 574, memory: 3_072),
            entry("whisper.cpp:large-v3", size: 3_095, memory: 5_120),
            entry("whisper.cpp:medium-q5_0", size: 539, memory: 2_048, installed: false),
        ]
        func pick(_ deleted: String, recommended: String, memory: UInt64) -> String? {
            RecognitionModelChoice.replacement(
                afterDeleting: deleted, installed: entries, recommendedID: recommended, physicalMemoryBytes: memory
            )?.id
        }
        XCTAssertEqual(pick("whisper.cpp:large-v3", recommended: "whisper.cpp:small-q5_1", memory: 16 * gb), "whisper.cpp:small-q5_1")
        // The recommended one is the deleted one: the largest that fits, never one not installed.
        XCTAssertEqual(pick("whisper.cpp:small-q5_1", recommended: "whisper.cpp:small-q5_1", memory: 16 * gb), "whisper.cpp:large-v3")
        XCTAssertEqual(pick("whisper.cpp:small-q5_1", recommended: "whisper.cpp:small-q5_1", memory: 8 * gb), "whisper.cpp:large-v3-turbo-q5_0")
        // Nothing fits: the smallest left.
        XCTAssertEqual(pick("whisper.cpp:small-q5_1", recommended: "whisper.cpp:small-q5_1", memory: gb / 4), "whisper.cpp:tiny-q5_1")
        XCTAssertNil(RecognitionModelChoice.replacement(afterDeleting: "x", installed: [], recommendedID: "x"))

        var settings = AppSettings(localASREnabled: true)
        settings.subtitleRecognitionMode = .alwaysLocal
        settings.localASRModelID = "whisper.cpp:large-v3"
        settings.localASRModelPath = "/models/ggml-large-v3.bin"
        XCTAssertEqual(RecognitionModelChoice.settings(settings, afterDeleting: "whisper.cpp:tiny-q5_1", replacement: nil), settings)

        let switched = RecognitionModelChoice.settings(settings, afterDeleting: "whisper.cpp:large-v3", replacement: entries[1])
        XCTAssertEqual(switched.localASRModelID, "whisper.cpp:small-q5_1")
        XCTAssertEqual(switched.localASRModelPath, entries[1].installedURL.path)
        XCTAssertTrue(switched.localASREnabled)
        XCTAssertEqual(switched.subtitleRecognitionMode, .alwaysLocal)

        let none = RecognitionModelChoice.settings(settings, afterDeleting: "whisper.cpp:large-v3", replacement: nil)
        XCTAssertEqual(none.localASRModelID, "")
        XCTAssertEqual(none.localASRModelPath, "")
        XCTAssertFalse(none.localASREnabled)
        XCTAssertEqual(none.subtitleRecognitionMode, .automatic)
    }

    // MARK: - What the list shows

    func testTheListShowsTheCurrentModelsAndOlderVariantsOnlyOnceInstalled() throws {
        let manifest = ASRModelManifest.recommendedWhisperCpp
        let store = ASRModelStore(directoryURL: directory, availableCapacityProvider: { _ in 1 << 40 })
        var entries = try manifest.models.map { ASRModelCatalogEntry(model: $0, status: try store.status(for: $0)) }
        let t: (String) -> String = { LocalizedStrings.string($0, language: .zhHans) }
        let size: (Int64) -> String = { "\($0 / 1_000_000) MB" }

        var rows = RecognitionModelRow.builtInRows(
            entries: entries, recommendedID: "whisper.cpp:small-q5_1",
            physicalMemoryBytes: 16 << 30, t: t, formatSize: size
        )
        XCTAssertEqual(rows.map(\.name), ["Tiny", "Base", "Small", "Medium", "Large v3 Turbo", "Large v3", "Large v3 完整版"])
        XCTAssertEqual(rows.filter(\.isRecommended).map(\.id), ["whisper.cpp:small-q5_1"])
        XCTAssertEqual(rows[2].summary, "多语言 · 均衡 · 190 MB")
        XCTAssertFalse(rows.contains { $0.isMemoryTight })

        // On an 8 GB Mac the full Large v3 (5 GB) is tight: said so, never recommended.
        rows = RecognitionModelRow.builtInRows(
            entries: entries, recommendedID: "whisper.cpp:large-v3",
            physicalMemoryBytes: 8 << 30, t: t, formatSize: size
        )
        let full = try XCTUnwrap(rows.last)
        XCTAssertTrue(full.isMemoryTight)
        XCTAssertFalse(full.isRecommended)
        XCTAssertEqual(full.summary, "多语言 · 这台 Mac 内存偏小，可能很慢 · 3095 MB")

        // An older variant shows up once it is on disk.
        let index = try XCTUnwrap(entries.firstIndex { $0.id == "whisper.cpp:small.en-q5_1" })
        let installed = ASRModelStatus(
            modelID: entries[index].id, state: .installed, installedURL: entries[index].installedURL,
            expectedSha256: entries[index].sha256, sizeBytes: entries[index].sizeBytes
        )
        entries[index] = ASRModelCatalogEntry(model: entries[index].model, status: installed)
        rows = RecognitionModelRow.builtInRows(entries: entries, recommendedID: "", physicalMemoryBytes: 16 << 30, t: t, formatSize: size)
        XCTAssertTrue(rows.contains { $0.id == "whisper.cpp:small.en-q5_1" && $0.summary.hasPrefix("英语 · 均衡") })
        XCTAssertFalse(rows.contains { $0.id == "whisper.cpp:small-q8_0" })

        // Every built-in model has a name, and no recorded placeholder gets one.
        for model in manifest.models {
            XCTAssertNotNil(RecognitionModelPresentation.displayName(forModelID: model.id, custom: [], t), model.id)
        }
        for recorded in ["Whisper", "whisper-1", "sidecar:local-precise", "", nil] as [String?] {
            XCTAssertNil(RecognitionModelPresentation.displayName(forModelID: recorded, custom: [], t))
        }
        XCTAssertEqual(RecognitionModelPresentation.estimatedMemoryMB(fileSizeBytes: 1_048_576_000), 1_812)
    }

    /// The reprocess picker lists models by name alone: no two built-in models share one.
    func testNoTwoBuiltInModelsShareAName() {
        let names = RecognitionModelPresentation.builtIn.map { $0.displayName { $0 } }
        XCTAssertEqual(Set(names).count, names.count, "\(names)")
        XCTAssertEqual(RecognitionModelPresentation.builtIn(id: "whisper.cpp:small.en-q5_1")?.name, "Small.en")
    }

    /// The list draws speed as 1–4 bolts and accuracy as 1–4 dots instead of a note in
    /// words; screen readers still hear the note.
    func testEveryBuiltInModelHasASpeedAndAnAccuracyLevel() throws {
        let expected: [String: (speed: Int, accuracy: Int)] = [
            "whisper.cpp:tiny-q5_1": (4, 1), "whisper.cpp:tiny-q8_0": (4, 1),
            "whisper.cpp:base-q5_1": (4, 2), "whisper.cpp:base-q8_0": (4, 2),
            "whisper.cpp:small-q5_1": (3, 2), "whisper.cpp:small-q8_0": (3, 2), "whisper.cpp:small.en-q5_1": (3, 2),
            "whisper.cpp:medium-q5_0": (2, 3),
            "whisper.cpp:large-v3-turbo-q5_0": (3, 3),
            "whisper.cpp:large-v3-q5_0": (1, 4), "whisper.cpp:large-v3": (1, 4),
        ]
        XCTAssertEqual(Set(RecognitionModelPresentation.builtIn.map(\.id)), Set(expected.keys))
        for model in RecognitionModelPresentation.builtIn {
            let levels = try XCTUnwrap(expected[model.id], model.id)
            XCTAssertEqual(model.speed, levels.speed, model.id)
            XCTAssertEqual(model.accuracy, levels.accuracy, model.id)
            XCTAssertTrue((1...4).contains(model.speed), model.id)
            XCTAssertTrue((1...4).contains(model.accuracy), model.id)
        }
        // Every model in the manifest has levels: none is left to fall back to words.
        for model in ASRModelManifest.recommendedWhisperCpp.models {
            XCTAssertNotNil(RecognitionModelPresentation.builtIn(id: model.id), model.id)
        }
        // Faster models are never also rated more accurate than slower ones in the main list.
        let listed = RecognitionModelPresentation.builtIn.filter(\.listedByDefault)
        for a in listed { for b in listed where a.speed > b.speed {
            XCTAssertLessThanOrEqual(a.accuracy, b.accuracy, "\(a.id) vs \(b.id)")
        } }

        // The rows carry the levels; the sentence stays for screen readers.
        let manifest = ASRModelManifest.recommendedWhisperCpp
        let store = ASRModelStore(directoryURL: directory, availableCapacityProvider: { _ in 1 << 40 })
        let entries = try manifest.models.map { ASRModelCatalogEntry(model: $0, status: try store.status(for: $0)) }
        let t: (String) -> String = { LocalizedStrings.string($0, language: .zhHans) }
        let rows = RecognitionModelRow.builtInRows(
            entries: entries, recommendedID: "", physicalMemoryBytes: 16 << 30, t: t, formatSize: { "\($0 / 1_000_000) MB" }
        )
        let small = try XCTUnwrap(rows.first { $0.id == "whisper.cpp:small-q5_1" })
        XCTAssertEqual(small.speed, 3)
        XCTAssertEqual(small.accuracy, 2)
        XCTAssertFalse(small.isEnglishOnly)
        XCTAssertEqual(small.sizeText, "190 MB")
        XCTAssertTrue(small.summary.contains("均衡"), "the old note is what screen readers say")
        for row in rows {
            XCTAssertNotNil(row.speed, row.id)
            XCTAssertNotNil(row.accuracy, row.id)
        }

        // The page draws them as symbols, and keeps the words for screen readers.
        let components = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/SettingsComponents.swift"))
        XCTAssertTrue(components.contains("\"bolt.fill\""))
        XCTAssertTrue(components.contains(".accessibilityLabel(accessibilityText)"))
        let page = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/SettingsRecognitionPane.swift"))
        XCTAssertTrue(page.contains("RecognitionModelTraitsLine("))
        XCTAssertTrue(page.contains("accessibilityText: row.isRecommended ? row.summary"))
    }

    // MARK: - The page itself

    func testTheRecognitionPageListsModelsWithNativeControlsAndConfirmsDeletes() throws {
        let page = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/SettingsRecognitionPane.swift"))
        XCTAssertTrue(page.contains("installLocalRecognitionModel(id: row.id, origin: .modelList)"))
        XCTAssertTrue(page.contains(".disabled(download.isRunning)"), "one download at a time")
        XCTAssertTrue(page.contains(".disabled(inUse)"), "a model a task needs cannot be deleted")
        XCTAssertTrue(page.contains("pendingModelDeletion = row"), "deleting asks first")
        // Deleting one model, deleting all of them (moved here from Storage), and turning on
        // cloud recognition (moved here from Subtitles) each ask first.
        XCTAssertEqual(page.components(separatedBy: ".confirmationDialog(").count - 1, 3)
        XCTAssertTrue(page.contains("Task.detached"), "model files are checked off the main thread")
        for term in ["sha256", "Whisper", "VAD", "runtime", "print("] {
            XCTAssertFalse(page.contains(term), term)
        }

        let subtitles = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/SettingsSubtitlesPane.swift"))
        let section = try XCTUnwrap(body(of: "private var recognitionSection", in: subtitles))
        // One row says which model is in use; its arrow opens the Recognition page, no sheet.
        // No second "识别模型" row repeats it.
        XCTAssertTrue(section.contains("localRecognitionRow"))
        XCTAssertFalse(section.contains("L.Models.rowTitle"))
        let row = try XCTUnwrap(body(of: "private var localRecognitionRow", in: subtitles))
        XCTAssertTrue(row.contains("selectedPane = .recognition"), "the arrow opens the Recognition page, no sheet")
        XCTAssertTrue(row.contains("currentRecognitionModelName"))
    }

    // MARK: - Reprocessing with another model

    func testTheReprocessModelMenuOnlyAppearsForRecognitionOnThisMac() {
        let local = SubtitleSourceKind.localASR.rawValue
        XCTAssertTrue(RecognitionModelPresentation.showsReprocessModelPicker(isQueued: false, subtitleMode: .srtOnly, subtitleSource: local))
        XCTAssertFalse(RecognitionModelPresentation.showsReprocessModelPicker(isQueued: true, subtitleMode: .srtOnly, subtitleSource: local))
        XCTAssertFalse(RecognitionModelPresentation.showsReprocessModelPicker(isQueued: false, subtitleMode: .off, subtitleSource: local))
        for source in [SubtitleSourceKind.cloudASR.rawValue, "platformManual", nil] as [String?] {
            XCTAssertFalse(RecognitionModelPresentation.showsReprocessModelPicker(isQueued: false, subtitleMode: .burnIn, subtitleSource: source))
        }
    }

    func testOpeningTheReprocessOptionsChangesNothingAndAnotherModelRecognizesAgain() throws {
        let t: (String) -> String = { LocalizedStrings.string($0, language: .zhHans) }
        let installed = [
            RecognitionModelOption(id: "whisper.cpp:small-q5_1", name: "Small"),
            RecognitionModelOption(id: "whisper.cpp:large-v3-q5_0", name: "Large v3"),
        ]
        // Made with an installed model: just the installed models, that one selected.
        XCTAssertEqual(
            RecognitionModelPresentation.reprocessOptions(installed: installed, original: "whisper.cpp:small-q5_1", currentModelName: "Large v3", t),
            installed
        )
        // Made with a model deleted since (or a placeholder): it stays, as the deleted original.
        for recorded in ["whisper.cpp:medium-q5_0", "Whisper"] {
            let options = RecognitionModelPresentation.reprocessOptions(installed: installed, original: recorded, currentModelName: "Large v3", t)
            XCTAssertEqual(options.first, RecognitionModelOption(id: recorded, name: "原来的模型（已删除）"))
            XCTAssertEqual(Array(options.dropFirst()), installed)
        }
        // No model recorded: "the current model" stands for nil.
        let unnamed = RecognitionModelPresentation.reprocessOptions(installed: installed, original: nil, currentModelName: "Large v3", t)
        XCTAssertEqual(unnamed.first, RecognitionModelOption(id: "", name: "当前：Large v3"))

        var original = LibraryProcessingConfiguration(subtitleMode: "srtOnly", subtitleSource: SubtitleSourceKind.localASR.rawValue)
        original.transcriptionModel = "whisper.cpp:small-q5_1"
        XCTAssertTrue(LibraryWorkspaceModel.changedFields(original: original, draft: original).isEmpty)

        var other = original
        other.transcriptionModel = "whisper.cpp:large-v3-q5_0"
        let changes = LibraryWorkspaceModel.changedFields(original: original, draft: other)
        XCTAssertEqual(changes, [.transcriptionModel])
        let plan = ReprocessPlanner.plan(for: ReprocessRequest(
            sourceVersionID: UUID(), changedFields: changes, configuration: other, previousConfiguration: original
        ))
        XCTAssertTrue(plan.steps.contains(.transcribe))

        let sheet = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/LibraryProcessingOptionsSheet.swift"))
        XCTAssertTrue(sheet.contains("set: { draft.transcriptionModel = $0.isEmpty ? nil : $0 }"), "\"\" goes back to nil, not to a change")
        XCTAssertTrue(sheet.contains("L.Models.reprocessEditsNote"))
        let inspector = try String(contentsOf: packageRoot().appendingPathComponent("Sources/Moongate/LibraryInspector.swift"))
        XCTAssertTrue(inspector.contains("processing?.actualModels.transcription ?? processing?.configuration.transcriptionModel"))
    }

    // MARK: - Fixtures

    private func model(_ id: String, file: String, size: Int64 = 9, sha: String = String(repeating: "a", count: 64)) throws -> ASRModelInfo {
        try ASRModelInfo(
            id: id, displayName: id, fileName: file,
            downloadURL: XCTUnwrap(URL(string: "https://huggingface.co/x/y/resolve/main/\(file)")),
            sizeBytes: size, sha256: sha, memoryRequiredMB: 64, license: "MIT", sourceDescription: "fixture"
        )
    }

    private func entry(_ id: String, size: Int64, memory: Int, installed: Bool = true) throws -> ASRModelCatalogEntry {
        let info = try ASRModelInfo(
            id: id, displayName: id, fileName: "\(id.replacingOccurrences(of: ":", with: "-")).bin",
            downloadURL: XCTUnwrap(URL(string: "https://huggingface.co/x/y/resolve/main/m.bin")),
            sizeBytes: size * 1_000_000, sha256: String(repeating: "a", count: 64), memoryRequiredMB: memory,
            license: "MIT", sourceDescription: "fixture"
        )
        let status = ASRModelStatus(
            modelID: id, state: installed ? .installed : .notInstalled,
            installedURL: directory.appendingPathComponent(info.fileName),
            expectedSha256: info.sha256, sizeBytes: info.sizeBytes
        )
        return ASRModelCatalogEntry(model: info, status: status)
    }

    private func sha256(_ data: Data) throws -> String {
        let file = directory.appendingPathComponent("hash-\(UUID().uuidString)")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try ASRModelStore.sha256(of: file)
    }

    private func request(localTrack: Bool) -> DownloadRequest {
        let track = SubtitleChoice(languageCode: "en", label: "English · Local recognition", sourceKind: .localASR)
        return DownloadRequest(
            url: "https://example.com/\(UUID().uuidString)",
            videoID: "models-\(UUID().uuidString)",
            formatID: "best",
            subtitleLangs: [],
            autoSubtitleLangs: [],
            subtitleTracks: localTrack ? [track] : [],
            primarySubtitleTrackID: localTrack ? track.id : nil,
            preferredSubtitleLanguageCode: localTrack ? "en" : nil,
            subtitleSourcePolicy: localTrack ? .forceLocalASR : .autoBest,
            destinationDirectory: directory
        )
    }

    private func videoInfo(id: String = "models") -> VideoInfo {
        VideoInfo(
            sourceURL: "https://example.com/\(id)", videoID: id, title: "Models fixture",
            durationText: nil, thumbnailURL: nil, uploader: nil,
            formats: [FormatChoice(id: "best", label: "Best")], subtitles: []
        )
    }

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func body(of declaration: String, in source: String) -> String? {
        guard let start = source.range(of: declaration),
              let open = source[start.upperBound...].firstIndex(of: "{") else { return nil }
        var depth = 0
        var cursor = open
        while cursor < source.endIndex {
            switch source[cursor] {
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return String(source[open...cursor]) }
            default: break
            }
            cursor = source.index(after: cursor)
        }
        return nil
    }
}

/// How many times a test store asked the volume for its free space.
private final class FreeSpaceQuestions: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Nothing here runs a task: an engine that is asked for anything is a bug.
private struct UnusedEngine: DownloadEngine {
    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    func analyze(url: String) async throws -> VideoInfo { throw MoongateError.analyzeFailed("not used") }
    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        XCTFail("not used")
        throw MoongateError.downloadFailed("not used")
    }
    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
    func invalidateInfoCache(for url: String) {}
}
