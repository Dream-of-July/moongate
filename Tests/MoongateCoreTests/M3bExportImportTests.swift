import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import Moongate
@testable import MoongateCore

/// M3b: exports, the file list, local videos and the original-language
/// subtitle file. Everything runs in temporary folders with fakes: no
/// network, no ffmpeg, nothing in the person's library or downloads.
@MainActor
final class M3bExportImportTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("m3b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Export menu model

    func testExportEntriesFollowWhatTheVersionHasOnDisk() throws {
        let root = directory!
        let item = try makeItem(root: root, files: [
            ("Trip/Trip.mp4", .video),
            ("Trip/Trip.zh-Hans.srt", .translatedSubtitle),
        ])
        let resolve = { LibraryFileLocation.url(for: $0, root: root) }
        let ready = ItemExportOptions.evaluate(
            version: item.latestVersion, isBusy: false, isExporting: false, resolve: resolve
        )
        XCTAssertTrue(ready.canExportSubtitleFile)
        XCTAssertTrue(ready.canBurn)
        XCTAssertNil(ready.burnedVideo)

        let id = item.id
        XCTAssertEqual(BrowseItemActions.exportEntries(id, options: ready), [
            BrowseItemEntry(command: .exportSubtitleFile, targets: [id]),
            BrowseItemEntry(command: .exportBurnedVideo, targets: [id]),
        ])

        // A running task or export: still listed, not enabled.
        let busy = ItemExportOptions.evaluate(
            version: item.latestVersion, isBusy: true, isExporting: false, resolve: resolve
        )
        XCTAssertFalse(busy.canBurn)
        XCTAssertEqual(BrowseItemActions.exportEntries(id, options: busy).map(\.isEnabled), [true, false])

        // Subtitle times being put back on the video's clock: a burn now would
        // take the old times and carry no re-burn mark.
        let retiming = ItemExportOptions.evaluate(
            version: item.latestVersion, isBusy: false, isExporting: false, isRetimingSubtitles: true, resolve: resolve
        )
        XCTAssertFalse(retiming.canBurn)
        XCTAssertEqual(BrowseItemActions.exportEntries(id, options: retiming).map(\.isEnabled), [true, false])

        // Nothing to export: entries stay, disabled.
        let bare = try makeItem(root: root, files: [("Bare/Bare.mp4", .video)])
        let nothing = ItemExportOptions.evaluate(
            version: bare.latestVersion, isBusy: false, isExporting: false, resolve: resolve
        )
        XCTAssertEqual(BrowseItemActions.exportEntries(bare.id, options: nothing).map(\.isEnabled), [false, false])
        // A video that is gone has no Export menu at all.
        XCTAssertEqual(BrowseItemActions.exportEntries(id, options: nil), [])
    }

    func testAnExistingBurnedVideoIsShownFirstAndCanBeMadeAgain() throws {
        let root = directory!
        let item = try makeItem(root: root, files: [
            ("Trip/Trip.mp4", .video),
            ("Trip/Trip.srt", .sourceSubtitle),
            ("Trip/Trip（字幕版）.mp4", .renderedVideo),
        ])
        let options = ItemExportOptions.evaluate(
            version: item.latestVersion, isBusy: false, isExporting: false,
            resolve: { LibraryFileLocation.url(for: $0, root: root) }
        )
        XCTAssertEqual(options.burnedVideo?.lastPathComponent, "Trip（字幕版）.mp4")
        let entries = BrowseItemActions.exportEntries(item.id, options: options)
        XCTAssertEqual(entries.map(\.command), [.exportSubtitleFile, .showBurnedVideo, .regenerateBurnedVideo])
        XCTAssertTrue(entries.allSatisfy(\.isEnabled))
        XCTAssertEqual(entries[1].calls, [.revealBurnedVideo(item.id)])
        XCTAssertEqual(entries[2].calls, [.exportBurnedVideo(item.id)])
        XCTAssertEqual(entries[0].calls, [.exportSubtitleFile(item.id)])
    }

    func testTheItemMenuOffersExportOnlyForOneVideo() throws {
        let one = UUID()
        let other = UUID()
        var facts = BrowseItemActions.Facts(
            primaryAction: { _ in .play },
            offersSecondaryRetry: { _ in false },
            canCancel: { _ in false },
            hasEditableQueuedOptions: { _ in false },
            canReprocess: { _ in true },
            hasFile: { _ in true },
            hasSourceLink: { _ in false },
            isPinned: { _ in false },
            canTrash: { _ in true }
        )
        XCTAssertTrue(BrowseItemActions.evaluate([one], facts: facts).export.isEmpty, "No facts, no menu")
        facts.exportOptions = { _ in ItemExportOptions(canExportSubtitleFile: true, canBurn: true) }
        XCTAssertEqual(BrowseItemActions.evaluate([one], facts: facts).export.map(\.command),
                       [.exportSubtitleFile, .exportBurnedVideo])
        XCTAssertTrue(BrowseItemActions.evaluate([one, other], facts: facts).export.isEmpty)
    }

    func testSubtitleFileWriterWritesEveryFormatWithTheChosenText() throws {
        let document = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
            .init(start: 0, end: 1.5, original: "Hello there", translation: "你好"),
            .init(start: 2, end: 3, original: "Bye", translation: "再见"),
        ])
        XCTAssertEqual(SubtitleFileExport.contents(for: document), [.bilingual, .translation, .original])
        for format in SubtitleExport.Format.allCases {
            for content in SubtitleExport.Content.allCases {
                let url = directory.appendingPathComponent("out-\(content.rawValue).\(format.fileExtension)")
                try SubtitleFileExport.write(document, format: format, content: content, to: url)
                XCTAssertEqual(
                    try String(contentsOf: url, encoding: .utf8),
                    SubtitleExport.render(document, format: format, content: content)
                )
            }
        }
        let srt = try String(contentsOf: directory.appendingPathComponent("out-translation.srt"), encoding: .utf8)
        XCTAssertTrue(srt.contains("你好"))
        XCTAssertFalse(srt.contains("Hello there"))

        let originalOnly = SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: [.init(start: 0, end: 1, original: "Only")])
        XCTAssertEqual(SubtitleFileExport.contents(for: originalOnly), [.original])
        XCTAssertThrowsError(try SubtitleFileExport.write(
            SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: []), format: .srt, content: .original,
            to: directory.appendingPathComponent("empty.srt")
        )) { XCTAssertEqual($0 as? SubtitleFileExport.WriteError, .empty) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("empty.srt").path))

        XCTAssertEqual(SubtitleFileExport.defaultFileName(title: "A/B: trip", format: .vtt), "A B  trip.vtt")
    }

    // MARK: - Disk space

    func testABurnIsRefusedWhenTheDiskIsShortAndNothingIsWritten() throws {
        let root = directory!
        let item = try makeItem(root: root, files: [
            ("Trip/Trip.mp4", .video),
            ("Trip/Trip.srt", .sourceSubtitle),
        ])
        let before = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Trip").path)
        let size: (URL) -> Int64? = { _ in 1_000 }

        let short = BurnedExportPlan.make(
            item: item, root: root, fileSize: size,
            available: { _ in 1_400 }, volume: { _ in "disk" }
        )
        XCTAssertEqual(short, .failure(.notEnoughSpace(
            BurnSpaceCheck.Shortfall(required: 1_500, available: 1_400, isTemporaryVolume: false)
        )))

        // Temporary files on another disk that is full.
        let temporary = directory.appendingPathComponent("tmp", isDirectory: true)
        let tempShort = BurnedExportPlan.make(
            item: item, root: root, temporaryDirectory: temporary, fileSize: size,
            available: { $0.path.hasPrefix(temporary.path) ? 10 : 1_000_000 },
            volume: { $0.path.hasPrefix(temporary.path) ? "other" : "disk" }
        )
        XCTAssertEqual(tempShort, .failure(.notEnoughSpace(
            BurnSpaceCheck.Shortfall(required: 1_500, available: 10, isTemporaryVolume: true)
        )))
        if case .failure(let refusal) = tempShort {
            XCTAssertFalse(BurnedExportPlan.message(for: refusal).isEmpty)
            XCTAssertFalse(BurnedExportPlan.message(for: refusal).contains("\n"), "One line")
        }

        guard case .success(let plan) = BurnedExportPlan.make(
            item: item, root: root, fileSize: size, available: { _ in 1_500 }, volume: { _ in "disk" }
        ) else { return XCTFail("Enough room must start") }
        XCTAssertEqual(plan.video.lastPathComponent, "Trip.mp4")
        XCTAssertEqual(plan.subtitle.lastPathComponent, "Trip.srt")
        XCTAssertEqual(plan.versionID, item.latestVersion?.id)

        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Trip").path).sorted(),
            before.sorted()
        )
    }

    func testABurnNeedsTheCleanOriginalAndASubtitle() throws {
        let root = directory!
        let noSubtitle = try makeItem(root: root, files: [("A/A.mp4", .video)])
        XCTAssertEqual(BurnedExportPlan.make(item: noSubtitle, root: root), .failure(.unavailable))
        // Only a burned video left: never burn onto it again.
        let onlyBurned = try makeItem(root: root, files: [
            ("B/B（字幕版）.mp4", .renderedVideo),
            ("B/B.srt", .sourceSubtitle),
        ])
        XCTAssertEqual(BurnedExportPlan.make(item: onlyBurned, root: root), .failure(.unavailable))
    }

    // MARK: - The queue's export entry point

    func testAnExportBurnsThroughTheQueueAndCountsAsOpenWork() async throws {
        let root = directory!
        let item = try makeItem(root: root, files: [
            ("Trip/Trip.mp4", .video),
            ("Trip/Trip.en.vtt", .sourceSubtitle),
        ])
        let queue = QueueManager(engine: StillDownloadEngine())
        let burner = FakeBurner()
        queue.makeExportBurner = { burner }
        let video = root.appendingPathComponent("Trip/Trip.mp4")
        let vtt = root.appendingPathComponent("Trip/Trip.en.vtt")

        let finished = expectation(description: "export finished")
        var outcome: Result<URL, Error>?
        let id = queue.startExport(
            libraryItemID: item.id,
            libraryVersionID: try XCTUnwrap(item.latestVersion?.id),
            video: video,
            subtitle: vtt,
            settings: AppSettings()
        ) { result in
            outcome = result
            finished.fulfill()
        }
        XCTAssertNotNil(id)
        XCTAssertEqual(queue.exportJob(forLibraryItem: item.id)?.id, id)
        XCTAssertEqual(queue.openTaskCount, 1, "An export keeps the app from updating under it")
        XCTAssertNil(queue.startExport(
            libraryItemID: item.id, libraryVersionID: UUID(), video: video, subtitle: vtt, settings: AppSettings()
        ) { _ in }, "One export per video at a time")
        XCTAssertTrue(queue.items.isEmpty, "An export is not a queue task and makes no version")

        await fulfillment(of: [finished], timeout: 5)
        let output = try XCTUnwrap(try outcome?.get())
        XCTAssertEqual(output.deletingLastPathComponent().standardizedFileURL,
                       video.deletingLastPathComponent().standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        XCTAssertNil(queue.exportJob(forLibraryItem: item.id))
        XCTAssertEqual(queue.openTaskCount, 0)

        // The VTT was turned into SRT outside the person's folder.
        let used = try XCTUnwrap(burner.subtitles.first)
        XCTAssertEqual(used.pathExtension, "srt")
        XCTAssertFalse(used.path.hasPrefix(root.path))
        XCTAssertEqual(burner.videos, [video])
        let folder = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Trip").path)
        XCTAssertEqual(Set(folder), ["Trip.mp4", "Trip.en.vtt", output.lastPathComponent])
    }

    func testACancelledOrFailedExportLeavesNoFile() async throws {
        let root = directory!
        let item = try makeItem(root: root, files: [("Trip/Trip.mp4", .video), ("Trip/Trip.srt", .sourceSubtitle)])
        let video = root.appendingPathComponent("Trip/Trip.mp4")
        let subtitle = root.appendingPathComponent("Trip/Trip.srt")
        let queue = QueueManager(engine: StillDownloadEngine())

        let burner = FakeBurner(waitsForCancel: true)
        queue.makeExportBurner = { burner }
        let cancelled = expectation(description: "cancelled")
        var cancelOutcome: Result<URL, Error>?
        let id = try XCTUnwrap(queue.startExport(
            libraryItemID: item.id, libraryVersionID: UUID(), video: video, subtitle: subtitle, settings: AppSettings()
        ) { cancelOutcome = $0; cancelled.fulfill() })
        try await waitUntil { burner.started }
        queue.cancelExport(id: id)
        await fulfillment(of: [cancelled], timeout: 5)
        guard case .failure(MoongateError.cancelled) = cancelOutcome else {
            return XCTFail("Expected a cancel, got \(String(describing: cancelOutcome))")
        }

        queue.makeExportBurner = { FakeBurner(fails: true) }
        let failed = expectation(description: "failed")
        var failOutcome: Result<URL, Error>?
        queue.startExport(
            libraryItemID: item.id, libraryVersionID: UUID(), video: video, subtitle: subtitle, settings: AppSettings()
        ) { failOutcome = $0; failed.fulfill() }
        await fulfillment(of: [failed], timeout: 5)
        guard case .failure = failOutcome else { return XCTFail("Expected a failure") }

        let folder = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Trip").path)
        XCTAssertEqual(Set(folder), ["Trip.mp4", "Trip.srt"])
        XCTAssertTrue(queue.exportJobs.isEmpty)
    }

    // MARK: - Recording the export

    func testAnExportIsRecordedUnderTheCurrentVersionAndReplacesTheOlderOne() throws {
        let root = directory!
        var item = try makeItem(root: root, files: [("Trip/Trip.mp4", .video), ("Trip/Trip.srt", .sourceSubtitle)])
        let versionID = try XCTUnwrap(item.latestVersion?.id)
        let first = root.appendingPathComponent("Trip/Trip（字幕版）.mp4")
        try Data("one".utf8).write(to: first)

        let recordedFirst = try XCTUnwrap(try BurnedExportPlan.record(output: first, in: item, versionID: versionID, root: root))
        XCTAssertTrue(recordedFirst.replaced.isEmpty)
        item = recordedFirst.item
        XCTAssertEqual(item.versions.count, 1, "An export never makes a version")
        XCTAssertEqual(item.latestVersion?.artifacts.filter { $0.role == .export }.map(\.relativePath),
                       ["Trip/Trip（字幕版）.mp4"])
        XCTAssertEqual(item.latestVersion?.artifacts.filter { $0.role == .video }.count, 1)
        XCTAssertFalse(item.latestVersion?.artifacts.contains { $0.role == .renderedVideo } ?? true)

        let second = root.appendingPathComponent("Trip/Trip（字幕版）-2.mp4")
        try Data("two".utf8).write(to: second)
        let recordedSecond = try XCTUnwrap(try BurnedExportPlan.record(output: second, in: item, versionID: versionID, root: root))
        XCTAssertEqual(recordedSecond.replaced, [first])
        XCTAssertEqual(recordedSecond.item.latestVersion?.artifacts.filter { $0.role == .export }.map(\.relativePath),
                       ["Trip/Trip（字幕版）-2.mp4"])
        // The clean original is untouched and still plays.
        XCTAssertEqual(BurnedExport.cleanVideo(in: try XCTUnwrap(recordedSecond.item.latestVersion))?.relativePath,
                       "Trip/Trip.mp4")

        // A finished task of the version still in memory does not drop it.
        let taskFiles = try XCTUnwrap(item.latestVersion?.artifacts.filter { $0.role != .export })
        let merged = LibraryWorkspaceModel.keepingExports(
            of: try XCTUnwrap(recordedSecond.item.latestVersion), in: taskFiles
        )
        XCTAssertEqual(merged.filter { $0.role == .export }.map(\.relativePath), ["Trip/Trip（字幕版）-2.mp4"])
        XCTAssertNil(try BurnedExportPlan.record(output: second, in: item, versionID: UUID(), root: root))

        // A reprocess never copies an export into the next version.
        XCTAssertFalse(ReprocessWorkspace.localReprocessArtifacts(from: try XCTUnwrap(recordedSecond.item.latestVersion), requiresCleanVideo: true)
            .contains { $0.role == .export })
    }

    func testTheExportRoleRoundTripsAndUnknownRolesSurvive() throws {
        let artifact = try LibraryArtifact(role: .export, relativePath: "Trip/Trip（字幕版）.mp4", size: 9)
        let data = try JSONEncoder().encode(artifact)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["role"] as? String, "export")
        XCTAssertEqual(try JSONDecoder().decode(LibraryArtifact.self, from: data), artifact)

        // What an older build does with "export" (it does not know it): read
        // it as .other and write the stored value back unchanged.
        var older = json
        older["role"] = "someRoleFromANewerBuild"
        let olderData = try JSONSerialization.data(withJSONObject: older)
        let decoded = try JSONDecoder().decode(LibraryArtifact.self, from: olderData)
        XCTAssertEqual(decoded.role, .other)
        let rewritten = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder().encode(decoded)) as? [String: Any]
        )
        XCTAssertEqual(rewritten["role"] as? String, "someRoleFromANewerBuild")
    }

    // MARK: - File list

    func testTheFileListShowsEveryVersionAndOnlyAllowsSafeRemovals() throws {
        let old = UUID()
        let current = UUID()
        let shared = try LibraryArtifact(role: .sourceSubtitle, relativePath: "Trip/Trip.srt", size: 10)
        let item = MoongateCore.LibraryItem(
            title: "Trip",
            versions: [
                LibraryVersion(id: old, number: 1, processing: completed(), artifacts: [
                    try LibraryArtifact(role: .video, relativePath: "Trip/Trip.mp4", size: 100),
                    shared,
                    try LibraryArtifact(role: .translatedSubtitle, relativePath: "Trip/Trip.zh-Hans.srt", size: 12),
                ], createdAt: Date(timeIntervalSince1970: 1)),
                LibraryVersion(id: current, number: 2, processing: completed(), artifacts: [
                    try LibraryArtifact(role: .video, relativePath: "Trip v2/Trip.mp4", size: 200),
                    shared,
                    try LibraryArtifact(role: .export, relativePath: "Trip v2/Trip（字幕版）.mp4", size: 300),
                ], createdAt: Date(timeIntervalSince1970: 2)),
            ]
        )
        let list = LibraryFileList.make(item: item, isBusy: false, exists: { _ in true }) { $0.size }
        XCTAssertEqual(list.versions.map(\.id), [current, old], "Current first")
        XCTAssertEqual(list.versions.map(\.isCurrent), [true, false])
        XCTAssertEqual(list.versions[0].totalSize, 510)
        XCTAssertEqual(list.versions[1].totalSize, 122)
        XCTAssertEqual(list.totalSize, 632)
        XCTAssertEqual(list.versions[0].files.map(\.size), [200, 10, 300])
        XCTAssertNil(list.versions[0].removal, "The current version never goes as a whole")
        XCTAssertEqual(list.versions[0].files.map(\.removal), [
            nil, nil, .export(versionID: current, artifactID: item.versions[1].artifacts[2].id),
        ], "The current version's video can never be removed; its export can")
        XCTAssertEqual(list.versions[1].removal, .version(old))

        let busy = LibraryFileList.make(item: item, isBusy: true, exists: { _ in true }) { $0.size }
        XCTAssertTrue(busy.versions.allSatisfy { $0.removal == nil && $0.files.allSatisfy { $0.removal == nil } })

        let root = directory!
        let removeOld = try XCTUnwrap(LibraryFileList.plan(.version(old), in: item, root: root))
        XCTAssertEqual(removeOld.item.versions.map(\.id), [current])
        XCTAssertEqual(removeOld.files.map(\.lastPathComponent).sorted(), ["Trip.mp4", "Trip.zh-Hans.srt"],
                       "A file the current version still lists stays")
        XCTAssertFalse(removeOld.files.contains(root.appendingPathComponent("Trip v2/Trip.mp4")))

        let removeExport = try XCTUnwrap(LibraryFileList.plan(
            .export(versionID: current, artifactID: item.versions[1].artifacts[2].id), in: item, root: root
        ))
        XCTAssertEqual(removeExport.files.map(\.lastPathComponent), ["Trip（字幕版）.mp4"])
        XCTAssertEqual(removeExport.item.latestVersion?.artifacts.map(\.role), [.video, .sourceSubtitle])

        XCTAssertNil(LibraryFileList.plan(.version(current), in: item, root: root))
        XCTAssertNil(LibraryFileList.plan(
            .export(versionID: current, artifactID: item.versions[1].artifacts[0].id), in: item, root: root
        ), "Only an export can go on its own")
    }

    func testAnOlderVersionWithTheOnlyVideoCannotBeRemoved() throws {
        // v1 finished with the video; a refresh (new quality) copied only the
        // subtitles into v2 and its download failed, so v2 has no video.
        let old = UUID()
        let current = UUID()
        let root = directory!
        let oldVideo = try LibraryArtifact(role: .video, relativePath: "Trip/Trip.mp4", size: 100)
        let oldSubtitle = try LibraryArtifact(role: .sourceSubtitle, relativePath: "Trip/Trip.srt", size: 10)
        let copiedSubtitle = try LibraryArtifact(role: .sourceSubtitle, relativePath: "Trip v2/Trip.srt", size: 10)
        var item = MoongateCore.LibraryItem(
            title: "Trip",
            versions: [
                LibraryVersion(id: old, number: 1, processing: completed(), artifacts: [oldVideo, oldSubtitle],
                               createdAt: Date(timeIntervalSince1970: 1)),
                LibraryVersion(id: current, number: 2, processing: completed(), artifacts: [copiedSubtitle],
                               createdAt: Date(timeIntervalSince1970: 2)),
            ]
        )
        for artifact in [oldVideo, oldSubtitle, copiedSubtitle] {
            let url = root.appendingPathComponent(artifact.relativePath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        XCTAssertEqual(item.latestVersion?.id, current)

        let list = LibraryFileList.make(item: item, isBusy: false, exists: { _ in true }) { $0.size }
        XCTAssertNil(list.versions.first { $0.id == old }?.removal, "v1 holds the item's only video")
        XCTAssertTrue(LibraryFileList.removalLosesVideo(old, in: item, exists: { _ in true }))
        XCTAssertNil(LibraryFileList.plan(.version(old), in: item, root: root), "Refused on disk too")

        // A burned-only video is still the only picture the item has.
        let burned = try LibraryArtifact(role: .renderedVideo, relativePath: "Trip/Trip（字幕版）.mp4", size: 100)
        var burnedOnly = item
        burnedOnly.versions[0].artifacts = [burned, oldSubtitle]
        XCTAssertTrue(LibraryFileList.removalLosesVideo(old, in: burnedOnly, exists: { _ in true }))

        // v2 lists a video, but its file is gone: v1's is still the only one.
        let missing = try LibraryArtifact(role: .video, relativePath: "Trip v2/Trip.mp4", size: 200)
        item.versions[1].artifacts.append(missing)
        XCTAssertNil(LibraryFileList.plan(.version(old), in: item, root: root))
        let onDisk = LibraryFileList.make(item: item, isBusy: false, exists: {
            FileManager.default.fileExists(atPath: root.appendingPathComponent($0.relativePath).path)
        }) { $0.size }
        XCTAssertNil(onDisk.versions.first { $0.id == old }?.removal)

        // Once v2's video is on disk, v1 can go.
        try Data("x".utf8).write(to: root.appendingPathComponent(missing.relativePath))
        let plan = try XCTUnwrap(LibraryFileList.plan(.version(old), in: item, root: root))
        XCTAssertEqual(plan.item.versions.map(\.id), [current])
        XCTAssertEqual(LibraryFileList.make(item: item, isBusy: false, exists: { _ in true }) { $0.size }
            .versions.first { $0.id == old }?.removal, .version(old))
    }

    // MARK: - Local videos

    func testDroppedFilesThatAreNotVideosAreTurnedAway() throws {
        let video = directory.appendingPathComponent("Clip.MOV")
        let text = directory.appendingPathComponent("notes.txt")
        let folder = directory.appendingPathComponent("Folder.mp4", isDirectory: true)
        try Data().write(to: video)
        try Data().write(to: text)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let (videos, rejected) = LocalVideoImport.partition([video, text, folder, video])
        XCTAssertEqual(videos, [video])
        XCTAssertEqual(rejected, [text, folder])
        XCTAssertFalse(LocalVideoImport.isVideo(URL(string: "https://example.com/a.mp4")!))
    }

    func testThePopoverForLocalVideosAsksForRecognitionWhenSubtitlesAreWanted() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "m3b-\(UUID().uuidString)"))
        let video = directory.appendingPathComponent("Clip.mp4")
        let settings = AppSettings()

        let without = AddPopoverModel(files: [video], recognition: nil, settings: settings, defaults: defaults)
        without.options.targetLanguage = nil
        XCTAssertEqual(without.pick(.subtitleFile, settings: settings), .needsRecognitionSetup)
        XCTAssertTrue(without.recognitionProblem)
        XCTAssertEqual(without.pick(.burnIn, settings: settings), .needsRecognitionSetup)
        XCTAssertEqual(without.pick(.videoOnly, settings: settings), .importFiles([video], configuration: nil))
        XCTAssertFalse(without.recognitionProblem)

        let local = AddPopoverModel(files: [video], recognition: .localASR, settings: settings, defaults: defaults)
        local.options.targetLanguage = nil
        guard case .importFiles(let files, let configuration?) = local.pick(.subtitleFile, settings: settings) else {
            return XCTFail("Expected an import with recognition")
        }
        XCTAssertEqual(files, [video])
        XCTAssertEqual(configuration.subtitleSourcePolicy, .forceLocalASR)
        XCTAssertEqual(configuration.subtitleMode, .off)
        XCTAssertTrue(configuration.keepsSourceSubtitle)

        let cloud = AddPopoverModel(files: [video], recognition: .cloudASR, settings: settings, defaults: defaults)
        cloud.options.targetLanguage = nil
        guard case .importFiles(_, let cloudConfiguration?) = cloud.pick(.burnIn, settings: settings) else {
            return XCTFail("Expected an import with cloud recognition")
        }
        XCTAssertEqual(cloudConfiguration.subtitleSourcePolicy, .cloudASR)
        XCTAssertEqual(cloudConfiguration.subtitleMode, .burnOriginal)
    }

    func testThePopoverForLocalVideosSaysImportAndHidesQuality() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "m3b-\(UUID().uuidString)"))
        let settings = AppSettings()
        let files = AddPopoverModel(
            files: [directory.appendingPathComponent("Clip.mp4")], recognition: .localASR,
            settings: settings, defaults: defaults
        )
        XCTAssertEqual(files.titleKey(for: .videoOnly), L.Import.videoOnly)
        XCTAssertEqual(files.titleKey(for: .subtitleFile), L.Add.subtitleFile)
        XCTAssertEqual(files.titleKey(for: .burnIn), L.Add.burnIn)
        XCTAssertFalse(files.showsQualityPicker, "Quality does nothing for a local file")

        let links = AddPopoverModel(links: ["https://example.com/v"], settings: settings, defaults: defaults)
        XCTAssertEqual(links.titleKey(for: .videoOnly), L.Add.videoOnly)
        XCTAssertTrue(links.showsQualityPicker)

        XCTAssertEqual(LocalizedStrings.string(L.Import.videoOnly, language: .zhHans), "只导入视频")
        XCTAssertEqual(LocalizedStrings.string(L.Import.dropToImport, language: .zhHant), "放開即可匯入")
        XCTAssertEqual(LocalizedStrings.string(L.Import.dropToImport, language: .en), "Drop to Import")
    }

    func testDroppingFilesPromisesAnImportNotADownload() {
        XCTAssertNil(DropHint.current(isLinkTargeted: false, isFileTargeted: false))
        XCTAssertEqual(DropHint.current(isLinkTargeted: true, isFileTargeted: false), .download)
        XCTAssertEqual(DropHint.current(isLinkTargeted: false, isFileTargeted: true), .importVideos)
        XCTAssertEqual(DropHint.current(isLinkTargeted: true, isFileTargeted: true), .importVideos)
        XCTAssertEqual(DropHint.download.titleKey, L.Library.dropToDownload)
        XCTAssertEqual(DropHint.importVideos.titleKey, L.Import.dropToImport)
    }

    func testTheImportPanelOffersOnlyVideosTheImportAccepts() throws {
        let types = LocalVideoImport.openPanelTypes
        XCTAssertFalse(types.isEmpty)
        for ext in ["mp3", "m4a", "wav", "pdf"] {
            let type = try XCTUnwrap(UTType(filenameExtension: ext))
            XCTAssertFalse(types.contains { type.conforms(to: $0) }, "\(ext) must not be offered")
        }
        for ext in ["mp4", "mov", "mkv", "m4v"] {
            let type = try XCTUnwrap(UTType(filenameExtension: ext))
            XCTAssertTrue(types.contains { type.conforms(to: $0) }, "\(ext) must be offered")
        }
    }

    /// The formats people bring from their own Mac: picked, accepted by an
    /// import, and recognised as the video by the pipeline and the library.
    func testCommonVideoFormatsAreImportedAndKnownAsVideos() throws {
        let types = LocalVideoImport.openPanelTypes
        for ext in ["mkv", "webm", "avi", "mov", "mp4", "m4v", "ts"] {
            XCTAssertTrue(PipelineRunner.videoExtensions.contains(ext), "\(ext) is a video to the pipeline")
            XCTAssertTrue(QueueManager.videoExtensions.contains(ext), "\(ext) is a video to the queue")
            XCTAssertTrue(LocalVideoImport.isVideo(directory.appendingPathComponent("Clip.\(ext.uppercased())")),
                          "\(ext) is imported, whatever its case")
            let type = try XCTUnwrap(UTType(filenameExtension: ext), ext)
            XCTAssertTrue(types.contains { type.conforms(to: $0) }, "\(ext) is offered in the open panel")
        }
    }

    func testTheSavePanelStartsWithTheTitleAndKeepsAnEditedName() {
        // A fresh NSSavePanel says "Untitled": the first name is the title.
        XCTAssertEqual(SubtitleFileExport.panelFileName(edited: nil, title: "Lecture", format: .srt), "Lecture.srt")
        XCTAssertEqual(SubtitleFileExport.panelFileName(edited: "Lecture.srt", title: "Lecture", format: .vtt),
                       "Lecture.vtt")
        XCTAssertEqual(SubtitleFileExport.panelFileName(edited: "My notes.vtt", title: "Lecture", format: .txt),
                       "My notes.txt")
        XCTAssertEqual(SubtitleFileExport.panelFileName(edited: "", title: "Lecture", format: .srt), "Lecture.srt")
    }

    func testAVideoOnlyImportClonesIntoTheLibraryAndLeavesTheOriginalAlone() async throws {
        let outside = directory.appendingPathComponent("Desktop", isDirectory: true)
        let root = directory.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let original = outside.appendingPathComponent("Trip.mp4")
        let bytes = Data("original video bytes".utf8)
        try bytes.write(to: original)
        let store = LibraryStore(directory: directory.appendingPathComponent("store", isDirectory: true))
        let engine = StillDownloadEngine()
        let queue = QueueManager(engine: engine)

        let outcome = await LocalVideoImport.run(
            [original], root: root, configuration: nil, settings: AppSettings(), store: store, queue: queue
        )

        XCTAssertEqual(outcome.imported.count, 1)
        XCTAssertTrue(outcome.failed.isEmpty)
        XCTAssertEqual(try Data(contentsOf: original), bytes, "The person's file is not moved or changed")
        let clone = root.appendingPathComponent("Trip/Trip.mp4")
        XCTAssertEqual(try Data(contentsOf: clone), bytes)

        let loadedItems = try await store.load().items
        let item = try XCTUnwrap(loadedItems.first)
        XCTAssertEqual(item.id, outcome.imported.first)
        XCTAssertEqual(item.title, "Trip")
        XCTAssertNil(item.source, "A local video has no web link")
        XCTAssertEqual(item.versions.count, 1)
        XCTAssertEqual(item.latestVersion?.artifacts.map(\.role), [.video])
        XCTAssertEqual(item.latestVersion?.artifacts.map(\.relativePath), ["Trip/Trip.mp4"])
        XCTAssertEqual(item.latestVersion?.processing.state, .completed)
        XCTAssertTrue(queue.items.isEmpty, "Video only: nothing runs")
        let downloads = await engine.downloadCallCount
        XCTAssertEqual(downloads, 0)

        // The same file again gets its own copy; nothing is replaced.
        let again = await LocalVideoImport.run(
            [original], root: root, configuration: nil, settings: AppSettings(), store: store, queue: queue
        )
        XCTAssertEqual(again.imported.count, 1)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Trip").path).sorted(),
            ["Trip-2.mp4", "Trip.mp4"]
        )
    }

    func testMixedLocalImportLeavesTheSourceAndKeepsEveryFailure() async throws {
        let root = directory.appendingPathComponent("Library", isDirectory: true)
        let source = directory.appendingPathComponent("Good.mp4")
        let missingA = directory.appendingPathComponent("Missing A.mp4")
        let missingB = directory.appendingPathComponent("Missing B.mp4")
        let bytes = Data("synthesized file bytes".utf8)
        try bytes.write(to: source)
        let store = LibraryStore(directory: directory.appendingPathComponent("store", isDirectory: true))
        let queue = QueueManager(engine: StillDownloadEngine())

        let outcome = await LocalVideoImport.run(
            [missingA, source, missingB], root: root, configuration: nil,
            settings: AppSettings(), store: store, queue: queue
        )

        XCTAssertEqual(outcome.imported.count, 1)
        XCTAssertEqual(outcome.failed.map(\.name), ["Missing A.mp4", "Missing B.mp4"])
        XCTAssertEqual(outcome.failed.map(\.position), [1, 3])
        XCTAssertEqual(outcome.failed.map(\.reason), [.fileMissing, .fileMissing])
        let items = try await store.load().items
        XCTAssertEqual(items.map(\.id), outcome.imported)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Good/Good.mp4")), bytes)
        XCTAssertTrue(queue.items.isEmpty)
    }

    func testAnImportWithSubtitlesRecognizesTheCloneWithoutDownloading() async throws {
        let outside = directory.appendingPathComponent("Desktop", isDirectory: true)
        let root = directory.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let original = outside.appendingPathComponent("Talk.mp4")
        try Data("talk".utf8).write(to: original)
        let store = LibraryStore(directory: directory.appendingPathComponent("store", isDirectory: true))
        let engine = StillDownloadEngine()
        let recognizer = FixedLocalASRGenerator()
        let queue = QueueManager(engine: engine, localASRGenerator: recognizer)

        var configuration = try XCTUnwrap(
            AddOptions(targetLanguage: nil, resolution: .best).configuration(for: .subtitleFile, settings: AppSettings())
        )
        configuration.subtitleSourcePolicy = .forceLocalASR
        let settings = AppSettings(localASREnabled: true, localASRModelID: "fixture")

        let outcome = await LocalVideoImport.run(
            [original], root: root, configuration: configuration, settings: settings, store: store, queue: queue
        )
        let itemID = try XCTUnwrap(outcome.imported.first)
        let task = try XCTUnwrap(queue.items.first)
        XCTAssertEqual(task.libraryItemID, itemID)
        XCTAssertTrue(task.request.url.hasPrefix("moongate-library://"))
        XCTAssertEqual(task.chineseMode, .off)
        let storedItems = try await store.load().items
        let stored = try XCTUnwrap(storedItems.first)
        XCTAssertEqual(task.libraryVersionID, stored.latestVersion?.id, "The task runs as the item's first version")

        try await waitUntil { queue.items.first?.stage == .done }
        let done = try XCTUnwrap(queue.items.first)
        let clone = root.appendingPathComponent("Talk/Talk.mp4").standardizedFileURL
        XCTAssertTrue(done.resultFiles.map(\.standardizedFileURL).contains(clone))
        let subtitle = try XCTUnwrap(done.resultFiles.first { $0.pathExtension == "srt" })
        XCTAssertTrue(subtitle.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path),
                      "Everything the task makes stays in the library folder")
        XCTAssertEqual(recognizer.videos.map(\.standardizedFileURL), [clone], "Recognition reads the clone")
        let downloads = await engine.downloadCallCount
        XCTAssertEqual(downloads, 0, "No network")
        XCTAssertEqual(try Data(contentsOf: original), Data("talk".utf8))
    }

    // MARK: - Subtitle file, no translation

    func testASubtitleFileWithoutTranslationKeepsTheSourceSubtitleOnly() async throws {
        let video = directory.appendingPathComponent("Lecture.mp4")
        let srt = directory.appendingPathComponent("Lecture.en.srt")
        try Data("video".utf8).write(to: video)
        try """
        1
        00:00:00,000 --> 00:00:02,000
        Welcome to the lecture.

        2
        00:00:02,500 --> 00:00:04,000
        Today we talk about the moon.

        """.write(to: srt, atomically: true, encoding: .utf8)

        let configuration = try XCTUnwrap(
            AddOptions(targetLanguage: nil, resolution: .best).configuration(for: .subtitleFile, settings: AppSettings())
        )
        XCTAssertEqual(configuration.subtitleMode, .off)
        XCTAssertTrue(configuration.picksSubtitleSource, "The download still chooses a subtitle")

        let track = SubtitleChoice(languageCode: "en", label: "English", sourceKind: .manual)
        let request = DownloadRequest(
            url: "https://example.com/lecture",
            videoID: "lecture",
            formatID: "best",
            subtitleLangs: ["en"],
            autoSubtitleLangs: [],
            subtitleTracks: [track],
            primarySubtitleTrackID: track.id,
            preferredSubtitleLanguageCode: "en",
            destinationDirectory: directory
        )
        let engine = StillDownloadEngine(files: [video, srt])
        let queue = QueueManager(engine: engine)
        let id = queue.enqueue(
            info: VideoInfo(
                sourceURL: request.url, videoID: "lecture", title: "Lecture", durationText: nil,
                thumbnailURL: nil, uploader: nil, formats: [FormatChoice(id: "best", label: "Best")], subtitles: [track]
            ),
            request: request,
            chineseMode: configuration.subtitleMode,
            settings: configuration.applying(to: AppSettings())
        )
        try await waitUntil { queue.items.first { $0.id == id }?.stage == .done }
        let done = try XCTUnwrap(queue.items.first { $0.id == id })
        XCTAssertTrue(done.resultFiles.contains(srt), "The source subtitle is the result")
        XCTAssertFalse(done.resultFiles.contains { TranslationLanguage.isTranslatedSubtitleFileName($0.lastPathComponent) })

        // As the library records it, the document is the original only.
        let artifacts = try done.resultFiles.map { file in
            try LibraryArtifact(
                role: LibraryArtifactRole.recorded(forFinishedFile: file, renderedVideo: nil),
                relativePath: file.lastPathComponent
            )
        }
        let version = LibraryVersion(
            number: 1,
            processing: ProcessingSummary(
                state: .completed, stage: .complete, progress: 1,
                configuration: LibraryProcessingConfiguration(subtitleMode: "off", subtitleSource: "manual")
            ),
            artifacts: artifacts
        )
        let loaded = try XCTUnwrap(SubtitleDocument.load(for: version) {
            LibraryFileLocation.url(for: $0, root: self.directory)
        })
        XCTAssertEqual(loaded.origin, .sourceSubtitle)
        XCTAssertTrue(loaded.document.cues.allSatisfy { $0.translation == nil })
        XCTAssertEqual(SubtitleFileExport.contents(for: loaded.document), [.original])
        XCTAssertEqual(
            BrowseWording.subtitleOutcome(version.processing.configuration, localizer: Localizer()),
            Localizer().t(L.Files.subtitleOutcomeOriginalFile)
        )
        let downloads = await engine.downloadCallCount
        XCTAssertEqual(downloads, 1)
    }

    // MARK: - Helpers

    private func completed() -> ProcessingSummary {
        ProcessingSummary(state: .completed, stage: .complete, progress: 1)
    }

    /// An item whose current version lists `files`, each written under `root`.
    private func makeItem(root: URL, files: [(String, LibraryArtifactRole)]) throws -> MoongateCore.LibraryItem {
        let artifacts = try files.map { path, role -> LibraryArtifact in
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if url.pathExtension == "vtt" {
                try "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nHello\n".write(to: url, atomically: true, encoding: .utf8)
            } else if url.pathExtension == "srt" {
                try "1\n00:00:00,000 --> 00:00:01,000\nHello\n".write(to: url, atomically: true, encoding: .utf8)
            } else {
                try Data("bytes".utf8).write(to: url)
            }
            return try LibraryArtifact(role: role, relativePath: path, size: 5)
        }
        return MoongateCore.LibraryItem(
            title: "Item",
            versions: [LibraryVersion(number: 1, processing: completed(), artifacts: artifacts)]
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

// MARK: - Fakes

/// Downloads nothing: returns the given files at once and counts calls.
private actor StillDownloadEngine: DownloadEngine {
    private let files: [URL]
    private(set) var downloadCallCount = 0

    init(files: [URL] = []) { self.files = files }

    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }

    func analyze(url: String) async throws -> VideoInfo {
        throw MoongateError.analyzeFailed("not used")
    }

    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        downloadCallCount += 1
        return DownloadResult(files: files)
    }

    func fetchSubtitleText(
        url: String,
        preferredLanguages: [String],
        control: TaskControlToken?
    ) async throws -> String? { nil }

    nonisolated func invalidateInfoCache(for url: String) {}
}

/// Writes "<stem>（字幕版）.mp4" next to the video like the real burner, or
/// fails, or waits until it is cancelled.
private final class FakeBurner: SubtitleBurner, @unchecked Sendable {
    private let lock = NSLock()
    private let fails: Bool
    private let waitsForCancel: Bool
    private var storedVideos: [URL] = []
    private var storedSubtitles: [URL] = []
    private var storedStarted = false

    init(fails: Bool = false, waitsForCancel: Bool = false) {
        self.fails = fails
        self.waitsForCancel = waitsForCancel
    }

    var videos: [URL] { lock.withLock { storedVideos } }
    var subtitles: [URL] { lock.withLock { storedSubtitles } }
    var started: Bool { lock.withLock { storedStarted } }

    func burn(
        video: URL,
        subtitle: URL,
        maxHeight: Int?,
        backend: EncodeBackend,
        alwaysH264: Bool,
        control: TaskControlToken?,
        outputTag: String?,
        subtitleFontScale: Double,
        subtitleAlignment: Int,
        subtitleColorBGRHex: String,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        lock.withLock {
            storedVideos.append(video)
            storedSubtitles.append(subtitle)
            storedStarted = true
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: subtitle.path))
        if waitsForCancel {
            while control?.isCancelled != true { try await Task.sleep(nanoseconds: 5_000_000) }
            throw MoongateError.cancelled
        }
        if fails { throw MoongateError.burnFailed("fixture") }
        progress(0.5)
        let output = UniqueFilename.url(
            in: video.deletingLastPathComponent(),
            stem: video.deletingPathExtension().lastPathComponent + (outputTag ?? "（字幕版）"),
            ext: "mp4",
            fileExists: { FileManager.default.fileExists(atPath: $0) }
        )
        try Data("burned".utf8).write(to: output)
        progress(1)
        return output
    }
}

/// Recognizes any video into a short English SRT next to it.
private final class FixedLocalASRGenerator: LocalASRSubtitleGenerator, @unchecked Sendable {
    private let lock = NSLock()
    private var storedVideos: [URL] = []

    var videos: [URL] { lock.withLock { storedVideos } }

    func generateSourceSubtitle(
        videoFile: URL,
        languageCode: String,
        promptMetadata: ASRPromptMetadata?,
        control: TaskControlToken?,
        progress: @escaping @Sendable (ASRProgress) -> Void
    ) async throws -> GeneratedLocalASRSource {
        lock.withLock { storedVideos.append(videoFile) }
        let output = videoFile.deletingPathExtension().appendingPathExtension("local-asr.\(languageCode).srt")
        try "1\n00:00:00,000 --> 00:00:01,000\nRecognized line\n\n"
            .write(to: output, atomically: true, encoding: .utf8)
        progress(ASRProgress(phase: .speechRecognition, completedUnits: 1, totalUnits: 1))
        return GeneratedLocalASRSource(url: output, confidence: nil)
    }
}
