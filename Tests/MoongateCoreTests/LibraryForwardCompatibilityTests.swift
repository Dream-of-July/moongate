import XCTest
@testable import Moongate
@testable import MoongateCore

/// The library file may have been written by another version of the app. What
/// this version does not understand has to survive every read and write.
final class LibraryForwardCompatibilityTests: XCTestCase {
    private typealias Object = [String: Any]

    private var directory: URL!
    private var fileURL: URL { directory.appendingPathComponent("library.json") }

    private let itemA = "AAAAAAAA-0000-4000-8000-000000000001"
    private let itemB = "BBBBBBBB-0000-4000-8000-000000000002"
    private let itemC = "CCCCCCCC-0000-4000-8000-000000000003"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoongateLibraryForward-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Schema versions

    func testSchema3WithoutItemsRoundTripsWithOnlyTheVersionChanged() async throws {
        let original: Object = ["folders": [Any](), "items": [Any](), "schemaVersion": 3, "tags": [Any]()]
        try write(original)

        let store = LibraryStore(directory: directory)
        try await store.save(try await store.load())

        XCTAssertEqual(try differingPaths(original, read()), ["schemaVersion"])
        XCTAssertEqual(try read()["schemaVersion"] as? Int, 4)
    }

    func testSchema3BackupShapeRoundTripsWithOnlyTheVersionChanged() async throws {
        // No `tags`, no optional keys, and no keys that only have a default.
        let original: Object = [
            "folders": [Any](),
            "schemaVersion": 3,
            "items": (0 ..< 16).map { index in
                item(id: UUID().uuidString.lowercased(), versions: [
                    version(artifacts: [artifact(path: "Clip \(index)/clip.mp4")]),
                ])
            },
        ]
        try write(original)

        let store = LibraryStore(directory: directory)
        let loaded = try await store.load()
        try await store.save(loaded)

        XCTAssertEqual(loaded.items.count, 16)
        XCTAssertEqual(loaded.schemaVersion, 4)
        XCTAssertEqual(try differingPaths(original, read()), ["schemaVersion"])
    }

    func testReadingAnOlderFileWithNothingToMigrateDoesNotWrite() async throws {
        try write(library(items: [item(id: itemA)]))
        let before = try Data(contentsOf: fileURL)

        let store = LibraryStore(directory: directory)
        _ = try await store.load()
        let interrupted = try await store.markActiveItemsInterrupted()

        XCTAssertEqual(interrupted, 0)
        XCTAssertEqual(try Data(contentsOf: fileURL), before)
        XCTAssertEqual(try fileNames(), ["library.json"])
    }

    func testVersions0To4AreReadable() async throws {
        for schema in 0 ... 4 {
            try write(["schemaVersion": schema, "items": [item(id: itemA)]])
            let loaded = try await LibraryStore(directory: directory).load()
            XCTAssertEqual(loaded.schemaVersion, 4)
            XCTAssertEqual(loaded.items.map(\.id.uuidString), [itemA], "schema \(schema)")
        }
    }

    func testNewerSchemaIsNeverWrittenByAnyMutation() async throws {
        // A newer file may use any shape, also one that would not decode.
        try write(["schemaVersion": 5, "items": ["by-id": [itemA: Object()]], "future": true])
        let newerBytes = try Data(contentsOf: fileURL)
        try write(library(items: [item(id: itemB)]), name: "library.old.json")
        let names = try fileNames()

        let store = LibraryStore(directory: directory)
        let new = LibraryItem(title: "New")
        let backupURL = directory.appendingPathComponent("library.old.json")
        let candidate = LibraryRecoveredCandidate(title: "x", relativePath: "x.mp4", size: nil, modifiedAt: nil)
        let processing = ProcessingSummary(state: .completed, stage: .complete, progress: 1)
        let attempts: [(String, () async throws -> Void)] = [
            ("load", { _ = try await store.load() }),
            ("save", { try await store.save(LibraryEnvelope(items: [new])) }),
            ("upsert", { try await store.upsert(new) }),
            ("insertIfAbsent", { try await store.insertIfAbsent(new) }),
            ("remove", { try await store.remove(itemID: new.id) }),
            ("mutate", { try await store.mutate { $0.items = [] } }),
            ("updateProcessing", {
                try await store.updateProcessing(itemID: new.id, versionID: new.id, processing: processing)
            }),
            ("markActiveItemsInterrupted", { try await store.markActiveItemsInterrupted() }),
            ("importRecovered", { try await store.importRecovered([candidate]) }),
            ("importBackup", { try await store.importBackup(at: backupURL) }),
        ]
        for (name, attempt) in attempts {
            do {
                try await attempt()
                XCTFail("\(name) must refuse a newer library")
            } catch {
                XCTAssertEqual(error as? LibraryStoreError, .unsupportedSchemaVersion(5), name)
            }
            XCTAssertEqual(try Data(contentsOf: fileURL), newerBytes, name)
            XCTAssertEqual(try fileNames(), names, name)
        }
    }

    // MARK: Unknown fields

    func testUnknownFieldsSurviveAChangeAtEveryLevel() async throws {
        let original = libraryWithUnknownFields()
        try write(original)

        let store = LibraryStore(directory: directory)
        var loaded = try await store.load()
        loaded.tags[0].name = "Renamed"
        loaded.items[0].title = "New title"
        loaded.items[0].note = "A note"
        loaded.items[0].versions[0].number = 7
        loaded.items[0].versions[0].processing.progress = 0.25
        loaded.items[0].versions[0].processing.configuration.quality = "720p"
        loaded.items[0].versions[0].processing.actualModels.translation = "other"
        loaded.items[0].versions[0].processing.attention = ProcessingAttention(
            kind: .fileMissing, primaryAction: .locateFile, stage: .complete,
            occurredAt: Date(timeIntervalSinceReferenceDate: 5)
        )
        let oldArtifact = loaded.items[0].versions[0].artifacts[0]
        loaded.items[0].versions[0].artifacts[0] = try LibraryArtifact(
            id: oldArtifact.id, role: oldArtifact.role, relativePath: "moved.mp4", size: 1
        )
        try await store.save(loaded)

        let saved = try read()
        let processing = "items[0].versions[0].processing"
        XCTAssertEqual(try differingPaths(original, saved), [
            "schemaVersion",
            "tags[0].name",
            "items[0].title",
            "items[0].note",
            "items[0].versions[0].number",
            "\(processing).progress",
            "\(processing).configuration.quality",
            "\(processing).actualModels.translation",
            "\(processing).attention.kind",
            "\(processing).attention.title",
            "\(processing).attention.summary",
            "\(processing).attention.primaryAction",
            "\(processing).attention.stage",
            "\(processing).attention.occurredAt",
            "items[0].versions[0].artifacts[0].relativePath",
            "items[0].versions[0].artifacts[0].size",
        ])
        let reread = try await LibraryStore(directory: directory).load()
        XCTAssertEqual(reread, loaded)
    }

    func testUnknownNumbersKeepTheirPrecision() async throws {
        let json = #"{"schemaVersion":3,"items":[],"big":123456789012345678901234567890,"max":18446744073709551615,"fraction":0.1234567890123456789,"flag":true}"#
        try Data(json.utf8).write(to: fileURL)

        let store = LibraryStore(directory: directory)
        try await store.upsert(LibraryItem(title: "New"))

        let text = try String(contentsOf: fileURL, encoding: .utf8)
        for literal in ["123456789012345678901234567890", "18446744073709551615", "0.1234567890123456789", ": true"] {
            XCTAssertTrue(text.contains(literal), literal)
        }
    }

    func testClearedKnownFieldsAreRemovedAndNotResurrected() async throws {
        try write(libraryWithUnknownFields())

        let store = LibraryStore(directory: directory)
        var loaded = try await store.load()
        loaded.items[0].source = nil
        loaded.items[0].versions[0].processing.attention = nil
        loaded.items[0].versions[0].processing.configuration.quality = nil
        loaded.items[0].versions[0].processing.actualModels.translation = nil
        try await store.save(loaded)

        let saved = try XCTUnwrap(items(in: read()).first)
        let processing = try XCTUnwrap((saved["versions"] as? [Object])?.first?["processing"] as? Object)
        XCTAssertNil(saved["source"])
        XCTAssertNil(processing["attention"])
        XCTAssertNil((processing["configuration"] as? Object)?["quality"])
        XCTAssertNil((processing["actualModels"] as? Object)?["translation"])
        XCTAssertEqual((processing["configuration"] as? Object)?["xConfiguration"] as? Int, 1)
        XCTAssertEqual(saved["xItem"] as? [String: [Int]], ["nested": [1, 2, 3]])
    }

    func testSourceInAnUnknownFormDoesNotHideTheVideo() async throws {
        var object = item(id: itemA)
        object["source"] = ["urlString": "https://example.com/v/1", "site": "example"]
        object["thumbnail"] = ["path": "thumb.png"]
        let original = library(items: [object])
        try write(original)

        let store = LibraryStore(directory: directory)
        var loaded = try await store.load()
        XCTAssertEqual(loaded.items.first?.source?.urlString, "https://example.com/v/1")
        XCTAssertNil(loaded.items.first?.thumbnail)
        loaded.items[0].isPinned = true
        try await store.save(loaded)

        XCTAssertEqual(try differingPaths(original, read()), ["schemaVersion", "items[0].isPinned"])
    }

    func testUndoBringsUnknownFieldsBack() async throws {
        let original = libraryWithUnknownFields()
        try write(original)

        let store = LibraryStore(directory: directory)
        let itemID = try XCTUnwrap(UUID(uuidString: itemA))
        let possiblyRemoved = try await store.remove(itemID: itemID)
        let removed = try XCTUnwrap(possiblyRemoved)
        XCTAssertEqual(items(in: try read()).count, 0)

        // Another write in between must not forget the removed record.
        try await store.upsert(LibraryItem(id: try XCTUnwrap(UUID(uuidString: itemB)), title: "Other"))
        try await store.insertIfAbsent(removed)

        let restored = try XCTUnwrap(items(in: read()).first { $0["id"] as? String == itemA })
        XCTAssertEqual(try differingPaths(items(in: original)[0], restored), [])
    }

    func testRemovedItemStaysRemoved() async throws {
        try write(library(items: [item(id: itemA), item(id: itemB)]))
        let store = LibraryStore(directory: directory)
        try await store.remove(itemID: try XCTUnwrap(UUID(uuidString: itemA)))
        try await store.upsert(LibraryItem(title: "New"))

        XCTAssertFalse(items(in: try read()).contains { $0["id"] as? String == itemA })
    }

    // MARK: Unknown values and unreadable records

    func testUnknownEnumValuesFallBackAndAreWrittenBackUnchanged() async throws {
        let original = library(items: [itemWithUnknownEnumValues()])
        try write(original)

        let store = LibraryStore(directory: directory)
        var loaded = try await store.load()
        let processing = try XCTUnwrap(loaded.items.first?.latestVersion?.processing)
        XCTAssertEqual(processing.state, .needsAttention)
        XCTAssertFalse(processing.state.isActive)
        XCTAssertEqual(processing.stage, .recovery)
        XCTAssertEqual(processing.attention?.kind, .needsReview)
        XCTAssertEqual(processing.attention?.primaryAction, .review)
        XCTAssertEqual(processing.attention?.stage, .recovery)
        XCTAssertEqual(loaded.items.first?.latestVersion?.artifacts.first?.role, .other)

        // Changing a neighbour leaves the unknown values alone.
        loaded.items[0].versions[0].processing.progress = 0.75
        loaded.items[0].versions[0].artifacts[0] = try LibraryArtifactRelinker.replacement(
            for: loaded.items[0].versions[0].artifacts[0],
            selectedURL: directory.appendingPathComponent("relinked.mp4"),
            managedRootURL: directory,
            size: nil,
            modifiedAt: nil
        )
        try await store.save(loaded)

        XCTAssertEqual(try differingPaths(original, read()), [
            "schemaVersion",
            "items[0].versions[0].processing.progress",
            "items[0].versions[0].artifacts[0].relativePath",
            // Free text is scrubbed on every write, whatever the kind is.
            "items[0].versions[0].processing.attention.title",
            "items[0].versions[0].processing.attention.summary",
        ])
    }

    /// The on-screen text sidecar is a role of its own. A build that does not
    /// know a role keeps it through the same path, shown here with one that
    /// is newer than this build.
    func testScreenTextRoleAndANewerRoleSurviveAStoreRoundTrip() async throws {
        var screen = artifact(path: "a.zh-Hans.screen.json")
        screen["role"] = "screenText"
        screen["glossCount"] = 3
        var newer = artifact(path: "a.zh-Hans.screen2.json")
        newer["role"] = "screenTextV2"
        let original = library(items: [
            item(id: itemA, versions: [version(artifacts: [artifact(path: "a.mp4"), screen, newer])]),
        ])
        try write(original)

        let store = LibraryStore(directory: directory)
        var loaded = try await store.load()
        XCTAssertEqual(loaded.items.first?.latestVersion?.artifacts.map(\.role), [.video, .screenText, .other])

        loaded.items[0].title = "Renamed"
        try await store.save(loaded)

        XCTAssertEqual(try differingPaths(original, read()), ["schemaVersion", "items[0].title"])
        let artifacts = try XCTUnwrap((items(in: read())[0]["versions"] as? [Object])?.first?["artifacts"] as? [Object])
        XCTAssertEqual(artifacts.map { $0["role"] as? String }, ["video", "screenText", "screenTextV2"])
        XCTAssertEqual(artifacts[1]["glossCount"] as? Int, 3)
    }

    func testAssigningTheFallbackValueReplacesTheUnknownOne() async throws {
        try write(library(items: [itemWithUnknownEnumValues()]))

        let store = LibraryStore(directory: directory)
        var loaded = try await store.load()
        loaded.items[0].versions[0].processing.state = .needsAttention
        loaded.items[0].versions[0].processing.stage = .recovery
        try await store.save(loaded)

        let version = try XCTUnwrap((items(in: read())[0]["versions"] as? [Object])?.first)
        let processing = try XCTUnwrap(version["processing"] as? Object)
        XCTAssertEqual(processing["state"] as? String, "needsAttention")
        XCTAssertEqual(processing["stage"] as? String, "recovery")
    }

    func testUnreadableItemKeepsItsPlaceAndDoesNotHideTheOthers() async throws {
        let unreadable: Object = ["id": itemB, "title": 42, "xFuture": ["a": 1]]
        try write(library(items: [item(id: itemA), unreadable, item(id: itemC)]))

        let store = LibraryStore(directory: directory)
        var loaded = try await store.load()
        let unreadableCount = await store.unreadableItemCount
        XCTAssertEqual(loaded.items.map(\.id.uuidString), [itemA, itemC])
        XCTAssertEqual(unreadableCount, 1)

        loaded.items[1].title = "Changed"
        loaded.items.append(LibraryItem(title: "New"))
        try await store.save(loaded)

        var saved = items(in: try read())
        XCTAssertEqual(saved.count, 4)
        XCTAssertEqual(saved.prefix(3).map { $0["id"] as? String }, [itemA, itemB, itemC])
        XCTAssertEqual(try differingPaths(unreadable, saved[1]), [])
        XCTAssertEqual(saved[3]["title"] as? String, "New")

        // Also when everything readable around it is removed.
        try await store.save(LibraryEnvelope())
        saved = items(in: try read())
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(try differingPaths(unreadable, saved[0]), [])
    }

    func testEntriesThatAreNotRecordsAreKept() async throws {
        try write(["schemaVersion": 3, "items": [NSNull(), item(id: itemA), "text"], "tags": ["plain tag"]])
        let store = LibraryStore(directory: directory)
        var loaded = try await store.load()
        let unreadableCount = await store.unreadableItemCount
        XCTAssertEqual(loaded.items.count, 1)
        XCTAssertEqual(unreadableCount, 2)

        loaded.items[0].title = "Changed"
        loaded.tags.append(LibraryTag(name: "New"))
        try await store.save(loaded)

        let saved = try read()
        let savedItems = try XCTUnwrap(saved["items"] as? [Any])
        XCTAssertTrue(savedItems[0] is NSNull)
        XCTAssertEqual((savedItems[1] as? Object)?["title"] as? String, "Changed")
        XCTAssertEqual(savedItems[2] as? String, "text")
        let savedTags = try XCTUnwrap(saved["tags"] as? [Any])
        XCTAssertEqual(savedTags.count, 2)
        XCTAssertEqual(savedTags[0] as? String, "plain tag")
    }

    func testUnreadableVersionAndArtifactAreKeptInPlace() async throws {
        let badVersion: Object = ["id": UUID().uuidString, "number": "two"]
        let badArtifact: Object = ["id": UUID().uuidString, "role": "video", "relativePath": "/absolute.mp4"]
        let object = item(id: itemA, versions: [
            version(number: 1, artifacts: [artifact(path: "a.mp4"), badArtifact, artifact(path: "b.srt")]),
            badVersion,
            version(number: 3),
        ])
        try write(library(items: [object]))

        let store = LibraryStore(directory: directory)
        var loaded = try await store.load()
        let unreadableCount = await store.unreadableItemCount
        XCTAssertEqual(unreadableCount, 0)
        XCTAssertEqual(loaded.items[0].versions.map(\.number), [1, 3])
        XCTAssertEqual(loaded.items[0].versions[0].artifacts.map(\.relativePath), ["a.mp4", "b.srt"])

        loaded.items[0].versions[0].artifacts.removeFirst()
        loaded.items[0].versions[1].processing.progress = 0.5
        try await store.save(loaded)

        let versions = try XCTUnwrap(items(in: read())[0]["versions"] as? [Object])
        XCTAssertEqual(versions.count, 3)
        XCTAssertEqual(try differingPaths(badVersion, versions[1]), [])
        let artifacts = try XCTUnwrap(versions[0]["artifacts"] as? [Object])
        XCTAssertEqual(artifacts.map { $0["relativePath"] as? String }, ["/absolute.mp4", "b.srt"])
    }

    func testRecordsWithoutDatesReadTheSameEveryTime() async throws {
        let original: Object = ["schemaVersion": 3, "items": [["id": itemA, "title": "No dates"]]]
        try write(original)
        let store = LibraryStore(directory: directory)
        let first = try await store.load()
        try await store.save(first)
        let second = try await store.load()

        XCTAssertEqual(first, second)
        XCTAssertEqual(try differingPaths(original, read()), ["schemaVersion"])
    }

    // MARK: Backup before the upgrade

    func testFirstUpgradingWriteKeepsTheOriginalBytes() async throws {
        try write(library(items: [item(id: itemA)]))
        let original = try Data(contentsOf: fileURL)

        let store = LibraryStore(directory: directory)
        try await store.upsert(LibraryItem(title: "One"))
        try await store.upsert(LibraryItem(title: "Two"))

        let backups = try fileNames().filter { $0.hasPrefix("library.before-v4-") }
        XCTAssertEqual(backups.count, 1, "Only the write that upgrades the file makes a backup.")
        let name = try XCTUnwrap(backups.first)
        XCTAssertNotNil(name.range(of: #"^library\.before-v4-\d{8}T\d{6}Z\.json$"#, options: .regularExpression))
        let backupURL = directory.appendingPathComponent(name)
        XCTAssertEqual(try Data(contentsOf: backupURL), original)
        let permissions = try FileManager.default.attributesOfItem(atPath: backupURL.path)[.posixPermissions]
        XCTAssertEqual((permissions as? NSNumber)?.intValue, 0o600)
    }

    func testFailedBackupBlocksTheWrite() async throws {
        try write(library(items: [item(id: itemA)]))
        let original = try Data(contentsOf: fileURL)
        let store = LibraryStore(directory: directory) { data, destination in
            if destination.lastPathComponent.hasPrefix("library.before-v4-") { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: destination)
        }

        do {
            try await store.upsert(LibraryItem(title: "New"))
            XCTFail("The write must not happen without a backup.")
        } catch LibraryStoreError.upgradeBackupFailed {}
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        let loaded = try await store.load()
        XCTAssertEqual(loaded.items.count, 1, "The library can still be read.")
    }

    func testRetryingAFailedUpgradeDoesNotPileUpBackups() async throws {
        try write(library(items: [item(id: itemA)]))
        let store = LibraryStore(directory: directory) { data, destination in
            if destination.lastPathComponent == "library.json" { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: destination)
        }
        for _ in 0 ..< 3 {
            do {
                try await store.upsert(LibraryItem(title: "New"))
                XCTFail("Expected the write to fail")
            } catch {}
        }
        XCTAssertEqual(try fileNames().filter { $0.hasPrefix("library.before-v4-") }.count, 1)
    }

    // MARK: Damaged and unreadable files

    func testDamagedFileIsReportedWithThePreservedFile() async throws {
        let damaged = Data("{\"schemaVersion\": 3, \"items\": [".utf8)
        try damaged.write(to: fileURL)

        let store = LibraryStore(directory: directory)
        let loaded = try await store.load()
        let reported = await store.damagedFileURL

        XCTAssertTrue(loaded.items.isEmpty)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(reported)), damaged)

        // The app stays usable and the report is not lost by the next write.
        try await store.upsert(LibraryItem(title: "New"))
        let afterWrite = await store.damagedFileURL
        XCTAssertEqual(afterWrite, reported)
    }

    func testSavingOverADamagedFilePreservesItFirst() async throws {
        let damaged = Data("not json".utf8)
        try damaged.write(to: fileURL)
        let store = LibraryStore(directory: directory)
        try await store.save(LibraryEnvelope(items: [LibraryItem(title: "New")]))

        let reported = await store.damagedFileURL
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(reported)), damaged)
        XCTAssertEqual(items(in: try read()).count, 1)
    }

    func testUnreadableFileIsAnErrorAndNotAnEmptyLibrary() async throws {
        try write(library(items: [item(id: itemA)]))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)
        let store = LibraryStore(directory: directory)

        do {
            _ = try await store.load()
            XCTFail("A file that cannot be read must not look like an empty library.")
        } catch {}
        do {
            try await store.upsert(LibraryItem(title: "New"))
            XCTFail("Nothing may be written over a file that cannot be read.")
        } catch {}

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        XCTAssertEqual(items(in: try read()).count, 1)
        XCTAssertEqual(try fileNames(), ["library.json"])
    }

    // MARK: Restore from a backup

    func testBackupsAreListedWithDateCountAndReadability() async throws {
        try write(library(items: []))
        try write(library(items: [item(id: itemA), item(id: itemB)]), name: "library.before-beta2-20261030T150648Z.json")
        try Data("broken".utf8).write(to: directory.appendingPathComponent("library.corrupt-1-x.json"))
        try write(["schemaVersion": 9], name: "library.newer.json")
        try Data("{}".utf8).write(to: directory.appendingPathComponent("settings.json"))
        try Data("{}".utf8).write(to: directory.appendingPathComponent("library.txt"))

        let backups = try await LibraryStore(directory: directory).backups()
        let byName = Dictionary(uniqueKeysWithValues: backups.map { ($0.url.lastPathComponent, $0) })

        XCTAssertEqual(Set(byName.keys), [
            "library.before-beta2-20261030T150648Z.json", "library.corrupt-1-x.json", "library.newer.json",
        ])
        let dated = try XCTUnwrap(byName["library.before-beta2-20261030T150648Z.json"])
        XCTAssertEqual(dated.itemCount, 2)
        XCTAssertEqual(dated.readability, .readable)
        XCTAssertEqual(dated.date, ISO8601DateFormatter().date(from: "2026-10-30T15:06:48Z"))
        XCTAssertEqual(byName["library.corrupt-1-x.json"]?.readability, .damaged)
        XCTAssertEqual(byName["library.newer.json"]?.readability, .newerVersion)
        XCTAssertEqual(backups.map(\.date), backups.map(\.date).sorted(by: >))
    }

    func testRestoreMergesWithoutTouchingExistingRecordsAndIsIdempotent() async throws {
        let backupName = "library.before-beta2-20261030T150648Z.json"
        var sameID = item(id: itemA)
        sameID["title"] = "Older title"
        let samePath = item(id: itemB, versions: [version(artifacts: [artifact(path: "known.mp4")])])
        var running = item(id: itemC, versions: [
            version(state: "downloading", artifacts: [artifact(path: "known.mp4"), artifact(path: "new.mp4")]),
        ])
        running["folderID"] = "F1"
        running["tags"] = ["Talks"]
        let withoutFiles = item(id: UUID().uuidString, versions: [version(state: "failed")])
        var backup = library(items: [sameID, samePath, running, withoutFiles])
        backup["tags"] = [["id": UUID().uuidString, "name": "Talks", "color": "red"]]
        try write(backup, name: backupName)
        let backupURL = directory.appendingPathComponent(backupName)
        let backupBytes = try Data(contentsOf: backupURL)

        let live = library(items: [
            item(id: itemA, versions: [version(artifacts: [artifact(path: "a.mp4")])]),
            // The path is known although this version cannot read the record.
            ["id": UUID().uuidString, "versions": [["artifacts": [["relativePath": "known.mp4"]]]]],
        ])
        try write(live)

        let store = LibraryStore(directory: directory)
        let now = Date(timeIntervalSinceReferenceDate: 900)
        let first = try await store.importBackup(at: backupURL, now: now)
        let afterFirst = try Data(contentsOf: fileURL)
        let second = try await store.importBackup(at: backupURL, now: now)

        XCTAssertEqual(first, 2)
        XCTAssertEqual(second, 0)
        XCTAssertEqual(try Data(contentsOf: fileURL), afterFirst)
        XCTAssertEqual(try Data(contentsOf: backupURL), backupBytes)

        let saved = items(in: try read())
        XCTAssertEqual(saved.count, 4)
        XCTAssertEqual(try differingPaths(items(in: live)[0], saved[0]), [])
        XCTAssertEqual(try differingPaths(items(in: live)[1], saved[1]), [])
        XCTAssertEqual(saved[2]["id"] as? String, itemC)
        XCTAssertEqual(saved[2]["folderID"] as? String, "F1")
        XCTAssertEqual(try differingPaths(withoutFiles, saved[3]), [])
        XCTAssertEqual((try read()["tags"] as? [Object])?.first?["color"] as? String, "red")

        let loaded = try await store.load()
        let restored = try XCTUnwrap(loaded.items.first { $0.id.uuidString == itemC })
        XCTAssertEqual(restored.latestVersion?.processing.state, .interrupted)
        XCTAssertEqual(restored.latestVersion?.processing.attention?.primaryAction, .restart)
    }

    func testB5F1BackupUsesCompleteLocationsIncludingUnreadableRecords() async throws {
        let store = LibraryStore(directory: directory)
        let firstRoot = "/synthetic/one"
        let secondRoot = "/synthetic/two"
        let path = "clip.mp4"
        func at(_ root: String) -> Object {
            var v = version(artifacts: [artifact(path: path)])
            v["rootPath"] = root
            return v
        }
        try write(library(items: [
            item(id: itemA, versions: [at(firstRoot)]),
            ["id": itemB, "versions": [at(secondRoot)]],
        ]))
        let different = UUID().uuidString
        let unreadableDuplicate = UUID().uuidString
        let defaultLocation = UUID().uuidString
        try write(library(items: [
            item(id: different, versions: [at("/synthetic/three")]),
            item(id: unreadableDuplicate, versions: [at(secondRoot)]),
            item(id: defaultLocation, versions: [at("")]),
        ]), name: "library.old.json")
        let url = directory.appendingPathComponent("library.old.json")
        let count = try await store.importBackup(at: url)
        XCTAssertEqual(count, 2)
        let loaded = try await store.load()
        XCTAssertEqual(Set(loaded.items.map(\.id.uuidString)), [itemA, different, defaultLocation])
        let repeated = try await store.importBackup(at: url)
        XCTAssertEqual(repeated, 0)
    }

    func testB5F1BackupReplacesOnlyBareRecordAtSameLocation() async throws {
        let store = LibraryStore(directory: directory)
        let path = "clip.mp4"
        let roots = ["/synthetic/one", "/synthetic/two"]
        try await store.importRecovered(roots.map {
            LibraryRecoveredCandidate(title: "clip", relativePath: path, size: nil, modifiedAt: nil, rootPath: $0)
        })
        var v = version(artifacts: [artifact(path: path)])
        v["rootPath"] = roots[0]
        var rich = item(id: itemA, versions: [v])
        rich["note"] = "Restored"
        try write(library(items: [rich]), name: "library.old.json")
        let url = directory.appendingPathComponent("library.old.json")
        let count = try await store.importBackup(at: url)
        XCTAssertEqual(count, 1)
        let loaded = try await store.load()
        XCTAssertEqual(Set(loaded.items.compactMap { $0.latestVersion?.rootPath }), Set(roots))
        XCTAssertEqual(loaded.items.count, 2)
        let repeated = try await store.importBackup(at: url)
        XCTAssertEqual(repeated, 0)
    }

    func testB5F1RemovalPrunesLastUserAndUndoRestoresOriginalTag() async throws {
        var original = libraryWithUnknownFields()
        let tag = try XCTUnwrap((original["tags"] as? [Object])?.first)
        var a = items(in: original)[0]
        a["tags"] = ["tech"]
        original["items"] = [a]
        try write(original)
        let store = LibraryStore(directory: directory)
        let removed = try await store.remove(itemID: UUID(uuidString: itemA)!)
        let empty = try await store.load()
        XCTAssertEqual(empty.tags, [])
        try await store.insertIfAbsent(XCTUnwrap(removed))
        let restored = try XCTUnwrap((try read()["tags"] as? [Object])?.first)
        XCTAssertEqual(try differingPaths(tag, restored), [])
    }

    func testB5F1BatchRemovalKeepsTagsOfUnreadableRecordsAndRestoresOthers() async throws {
        var a = item(id: itemA)
        a["tags"] = ["Solo", "Shared"]
        var b = item(id: itemB)
        b["tags"] = ["solo"]
        let solo = LibraryTag(name: "Solo")
        let shared = LibraryTag(name: "Shared")
        var original = library(items: [a, b, ["id": itemC, "tags": ["shared"]]])
        original["tags"] = [try LibraryDocument.encodedObject(solo), try LibraryDocument.encodedObject(shared)]
        try write(original)
        let store = LibraryStore(directory: directory)
        let removal = await LibraryWorkspaceModel.removeRecords(
            [UUID(uuidString: itemA)!, UUID(uuidString: itemB)!], from: store
        )
        XCTAssertNil(removal.error)
        let remaining = try await store.load()
        XCTAssertEqual(remaining.tags, [shared])
        for item in removal.removed { try await store.insertIfAbsent(item) }
        let restored = try await store.load()
        XCTAssertEqual(Set(restored.tags.map(\.id)), [solo.id, shared.id])
    }

    func testB5F1RemoveTagKeepsUnreadableUser() async throws {
        var a = item(id: itemA)
        a["tags"] = ["Tech"]
        let tag = LibraryTag(name: "Tech")
        var original = library(items: [a, ["id": itemB, "tags": ["tech"]]])
        original["tags"] = [try LibraryDocument.encodedObject(tag)]
        try write(original)
        let store = LibraryStore(directory: directory)
        try await store.removeTag("Tech", itemID: UUID(uuidString: itemA)!)
        let loaded = try await store.load()
        XCTAssertEqual(loaded.tags, [tag])
    }

    func testB5F1TrashMutationPrunesTagsAndReturnsPersistedEnvelope() async throws {
        let store = LibraryStore(directory: directory)
        let tag = LibraryTag(name: "Tech")
        let item = LibraryItem(title: "Video", tags: ["tech"])
        try await store.save(LibraryEnvelope(tags: [tag], items: [item]))
        let updated = try await store.mutate { library in
            try PhoneLibraryTrash.move(item.id, in: &library, expected: item,
                                       defaultRoot: URL(fileURLWithPath: "/synthetic"),
                                       chosenRoot: URL(fileURLWithPath: "/synthetic"),
                                       check: {}, trash: { _ in XCTFail("No file should move") })
        }
        XCTAssertEqual(updated.items, [])
        XCTAssertEqual(updated.tags, [])
        let loaded = try await store.load()
        XCTAssertEqual(loaded.tags, [])
        try await store.upsert(item)
        let restored = try await store.load()
        XCTAssertEqual(restored.tags, [tag])
    }

    // MARK: Restore after a disk scan

    func testRestoreReplacesBareScanRecordsWithTheBackupsRecord() async throws {
        let store = LibraryStore(directory: directory)
        try await store.importRecovered(["Talk/a.mp4", "Talk/b.mp4", "Other/c.mp4"].map(candidate))

        var rich = item(id: itemA, versions: [version(artifacts: [
            artifact(path: "Talk/a.mp4"), artifact(path: "Talk/b.mp4"), artifact(path: "Talk/a.srt"),
        ])])
        rich["title"] = "A talk"
        rich["note"] = "Watch again"
        rich["tags"] = ["Talks"]
        rich["folderID"] = "F1"
        try write(library(items: [rich]), name: "library.old.json")
        let backupURL = directory.appendingPathComponent("library.old.json")

        let first = try await store.importBackup(at: backupURL)
        let afterFirst = try Data(contentsOf: fileURL)
        let second = try await store.importBackup(at: backupURL)

        XCTAssertEqual(first, 1)
        XCTAssertEqual(second, 0)
        XCTAssertEqual(try Data(contentsOf: fileURL), afterFirst)
        let saved = items(in: try read())
        XCTAssertEqual(saved.map { $0["title"] as? String }, ["A talk", "c"])
        XCTAssertEqual(try differingPaths(rich, saved[0]), [])
        let loaded = try await store.load()
        XCTAssertEqual(Set(loaded.tags.map(\.name)), ["已恢复", "Talks"], "c still uses the tag")

        // A later scan finds nothing that the restored record already has.
        let rescanned = try await store.importRecovered([candidate("Talk/a.mp4"), candidate("Talk/b.mp4")])
        XCTAssertEqual(rescanned, 0)
    }

    func testRestoreDropsTheRecoveredTagOnlyWhenNothingUsesIt() async throws {
        try write(library(items: [item(id: itemA, versions: [version(artifacts: [artifact(path: "a.mp4")])])]),
                  name: "library.old.json")
        let backupURL = directory.appendingPathComponent("library.old.json")
        let store = LibraryStore(directory: directory)

        try await store.importRecovered([candidate("a.mp4")])
        let first = try await store.importBackup(at: backupURL)
        var loaded = try await store.load()
        XCTAssertEqual(first, 1)
        XCTAssertEqual(loaded.items.map(\.id.uuidString), [itemA])
        XCTAssertEqual(loaded.tags, [])

        // An item this version cannot read still counts as a user of the tag.
        try write(["schemaVersion": 4, "items": [["id": itemB, "tags": ["已恢复"]]]])
        try await store.importRecovered([candidate("a.mp4")])
        let second = try await store.importBackup(at: backupURL)
        loaded = try await store.load()
        XCTAssertEqual(second, 1)
        XCTAssertEqual(loaded.tags.map(\.name), ["已恢复"])
    }

    func testRestoreLeavesScanRecordsAloneOnceTheyWereEdited() async throws {
        try write(library(items: [item(id: itemA, versions: [version(artifacts: [artifact(path: "a.mp4")])])]),
                  name: "library.old.json")
        let backupURL = directory.appendingPathComponent("library.old.json")
        let source = try XCTUnwrap(LibrarySourceDescriptor(urlString: "https://example.com/v/1"))
        let edits: [(String, (inout MoongateCore.LibraryItem) -> Void)] = [
            ("title", { $0.title = "Mine" }),
            ("note", { $0.note = "Mine" }),
            ("added tag", { $0.tags.append("Mine") }),
            ("removed tag", { $0.tags = [] }),
            ("pinned", { $0.isPinned = true }),
            ("source", { $0.source = source }),
            ("relinked", { $0.updatedAt = Date() }),
            ("second version", { $0.versions.append(LibraryVersion(number: 2, processing: $0.versions[0].processing)) }),
            ("stage", { $0.versions[0].processing.stage = .complete }),
        ]
        for (name, edit) in edits {
            try? FileManager.default.removeItem(at: fileURL)
            let store = LibraryStore(directory: directory)
            try await store.importRecovered([candidate("a.mp4")])
            var loaded = try await store.load()
            edit(&loaded.items[0])
            try await store.save(loaded)
            let before = try Data(contentsOf: fileURL)

            let count = try await store.importBackup(at: backupURL)
            XCTAssertEqual(count, 0, name)
            XCTAssertEqual(try Data(contentsOf: fileURL), before, name)
        }
    }

    func testRestoreKeepsAScanRecordThatHoldsUnknownFields() async throws {
        try write(library(items: [item(id: itemA, versions: [version(artifacts: [artifact(path: "a.mp4")])])]),
                  name: "library.old.json")
        let store = LibraryStore(directory: directory)
        try await store.importRecovered([candidate("a.mp4")])
        var stored = try read()
        var storedItems = items(in: stored)
        storedItems[0]["rating"] = 5
        stored["items"] = storedItems
        try write(stored)

        let count = try await store.importBackup(at: directory.appendingPathComponent("library.old.json"))
        XCTAssertEqual(count, 0)
        XCTAssertEqual(items(in: try read()).first?["rating"] as? Int, 5)
    }

    func testRestoreKeepsAScanRecordWhoseFileTheBackupDoesNotHave() async throws {
        let store = LibraryStore(directory: directory)
        try await store.importRecovered([candidate("a.mp4")])
        try write(library(items: [item(id: itemA, versions: [version(artifacts: [artifact(path: "b.mp4")])])]),
                  name: "library.old.json")
        let count = try await store.importBackup(at: directory.appendingPathComponent("library.old.json"))
        XCTAssertEqual(count, 1)
        XCTAssertEqual(items(in: try read()).map { $0["title"] as? String }, ["a", "Video"])
    }

    func testBackupReportsItemsItCannotRead() async throws {
        try write(library(items: [item(id: itemA), ["id": itemB, "title": 1]]), name: "library.old.json")
        let store = LibraryStore(directory: directory)
        let backups = try await store.backups()
        XCTAssertEqual(backups.first?.itemCount, 1)
        XCTAssertEqual(backups.first?.unreadableItemCount, 1)
        let count = try await store.importBackup(at: directory.appendingPathComponent("library.old.json"))
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testRestoreResultMentionsUnreadableItemsOnlyWhenThereAreAny() {
        let previous = CoreL10n.language
        defer { CoreL10n.setLanguage(previous) }
        CoreL10n.setLanguage(.zhHans)
        XCTAssertEqual(LibraryWorkspaceModel.restoreResult(restored: 16, unreadable: 0), "已恢复 16 个视频")
        XCTAssertEqual(LibraryWorkspaceModel.restoreResult(restored: 14, unreadable: 2), "已恢复 14 个视频，另有 2 个无法读取。")
        XCTAssertEqual(LibraryWorkspaceModel.restoreResult(restored: 0, unreadable: 0), "备份里的视频都已在资料库中")
        XCTAssertEqual(LibraryWorkspaceModel.restoreResult(restored: 0, unreadable: 2), "没有新的视频可加入，另有 2 个无法读取。")
    }

    func testRestoreLeavesUnreadableRecordsAlone() async throws {
        var unreadable = item(id: itemA, versions: [version(artifacts: [artifact(path: "a.mp4")])])
        unreadable["createdAt"] = "not a date"
        try write(library(items: [unreadable]))
        let good = item(id: itemA, versions: [version(artifacts: [artifact(path: "a.mp4")])])
        try write(library(items: [good]), name: "library.old.json")
        let store = LibraryStore(directory: directory)

        let count = try await store.importBackup(at: directory.appendingPathComponent("library.old.json"))

        XCTAssertEqual(count, 0, "The unreadable screen must not promise that a restore brings these back.")
        XCTAssertEqual(try differingPaths(items(in: read()), [unreadable]), [])
    }

    // MARK: Finding videos on disk

    func testDiskScanSkipsDownloadIntermediatesOnly() async throws {
        let downloads = directory.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let intermediates = [
            "Talk [abc-1_2].transcoding.1A2B3C4D.mp4", "Talk [abc-1_2].f137.mp4", "Talk [abc-1_2].f251-drc.webm", "Talk [abc-1_2].f30080.mp4",
            "Talk [abc-1_2].fhls-1080p.mp4", "Talk [abc-1_2].temp.mp4",
            "Talk [abc-1_2].fhls-audio-en.mp4", "Talk [abc-1_2].fhls-fastly_skyfire-audio-high-Original.mp4",
            "Talk [abc-1_2].fhttp-dash-audio.mp4"
        ]
        let videos = [
            "Aperture.f16.mp4", "Talk [abc-1_2].final.mp4", "Talk [abc-1_2].mp4",
            "Talk [abc-1_2].zh.mp4", "Weather.temp.mp4", "Talk [abc-1_2].fr.mp4", "Talk [abc-1_2].fil.mp4"
        ]
        for name in intermediates + videos {
            try Data("movie".utf8).write(to: downloads.appendingPathComponent(name))
        }

        let found = try await LibraryStore(directory: directory).discoverLegacyDownloads(at: downloads)

        XCTAssertEqual(Set(found.map(\.relativePath)), Set(videos))
    }

    @MainActor
    func testFindOnDiskNamesThePausedDownloadWhenWaitingWouldNotHelp() {
        let previous = CoreL10n.language
        defer { CoreL10n.setLanguage(previous) }
        CoreL10n.setLanguage(.zhHans)
        let wait = "任务还在进行，结束后再找。"
        let paused = "有暂停的任务，先继续或取消它。"

        XCTAssertNil(LibraryWorkspaceModel.findOnDiskBlocker([]))
        XCTAssertNil(LibraryWorkspaceModel.findOnDiskBlocker([(.queued, true), (.done, false), (.cancelled, false)]))
        XCTAssertEqual(LibraryWorkspaceModel.findOnDiskBlocker([(.downloading, true)]), paused)
        XCTAssertEqual(LibraryWorkspaceModel.findOnDiskBlocker([(.downloading, false)]), wait)
        XCTAssertEqual(LibraryWorkspaceModel.findOnDiskBlocker([(.downloading, true), (.burning, false)]), wait)
        XCTAssertEqual(LibraryWorkspaceModel.findOnDiskBlocker([(.cancelling, true)]), wait)
    }

    // MARK: Edits next to a running task

    func testEditsKeepWhatATaskSavedInTheMeantime() async throws {
        let id = try XCTUnwrap(UUID(uuidString: itemA))
        try write(library(items: [item(id: itemA, versions: [version(state: "downloading")])]))
        let store = LibraryStore(directory: directory)
        let before = try await store.load()

        // The task finishes after the window last read the library.
        let video = try LibraryArtifact(role: .video, relativePath: "a.mp4")
        try await store.mutate { library in
            library.items[0].versions[0].processing.state = .completed
            library.items[0].versions[0].artifacts = [video]
        }
        try await store.setPinned(true, itemID: id)
        try await store.setNote("Watch", itemID: id)
        try await store.addTag("Talks", itemID: id)
        try await store.addTag("talks", itemID: id)

        let after = try await store.load()
        XCTAssertEqual(after.items[0].versions[0].processing.state, .completed)
        XCTAssertEqual(after.items[0].versions[0].artifacts, [video])
        XCTAssertTrue(after.items[0].isPinned)
        XCTAssertEqual(after.items[0].note, "Watch")
        XCTAssertEqual(after.items[0].tags, ["Talks"])
        XCTAssertEqual(after.tags.map(\.name), ["Talks"])
        XCTAssertEqual(after.items[0].updatedAt, before.items[0].updatedAt, "Describing a video is not activity.")

        try await store.setNote(nil, itemID: id)
        try await store.removeTag("Talks", itemID: id)
        let cleared = try await store.load()
        XCTAssertNil(cleared.items[0].note)
        XCTAssertEqual(cleared.items[0].tags, [])
        XCTAssertEqual(cleared.tags, [])
        XCTAssertEqual(cleared.items[0].versions[0].artifacts, [video])
    }

    func testEditingARemovedItemDoesNotBringItBack() async throws {
        let store = LibraryStore(directory: directory)
        try await store.setPinned(true, itemID: UUID())
        try await store.addTag("Talks", itemID: UUID())
        let library = try await store.load()
        XCTAssertEqual(library.items, [])
        XCTAssertEqual(library.tags, [])
    }

    func testRelinkChangesOnlyTheArtifactThePersonSaw() async throws {
        let missing = try LibraryArtifact(role: .video, relativePath: "old.mp4")
        let subtitle = try LibraryArtifact(role: .sourceSubtitle, relativePath: "old.srt")
        let found = try LibraryArtifact(role: .video, relativePath: "new.mp4")
        let version = LibraryVersion(
            number: 1,
            processing: ProcessingSummary(
                state: .failed,
                stage: .complete,
                progress: 1,
                attention: ProcessingAttention(kind: .fileMissing, primaryAction: .locateFile, stage: .complete)
            ),
            artifacts: [missing, subtitle]
        )
        let item = MoongateCore.LibraryItem(title: "Video", versions: [version])
        let store = LibraryStore(directory: directory)
        try await store.upsert(item)
        try await store.setPinned(true, itemID: item.id)

        try await store.relinkArtifact(missing, to: found, itemID: item.id, versionID: version.id)
        var stored = try await store.load().items[0]
        XCTAssertEqual(stored.versions[0].artifacts, [found, subtitle])
        XCTAssertEqual(stored.versions[0].processing.state, .completed)
        XCTAssertNil(stored.versions[0].processing.attention)
        XCTAssertTrue(stored.isPinned)

        let other = try LibraryArtifact(role: .video, relativePath: "other.mp4")
        try await store.relinkArtifact(missing, to: other, itemID: item.id, versionID: version.id)
        stored = try await store.load().items[0]
        XCTAssertEqual(stored.versions[0].artifacts, [found, subtitle], "The missing artifact is already gone.")
    }

    func testRelinkedFileReplacesThePathATaskStillNames() throws {
        let version = UUID()
        let old = try LibraryArtifact(role: .video, relativePath: "a.mp4")
        let subtitle = try LibraryArtifact(role: .sourceSubtitle, relativePath: "a.srt")
        let moved = try LibraryArtifact(role: .video, relativePath: "Talks/a.mp4")
        let movedAgain = try LibraryArtifact(role: .video, relativePath: "Best/a.mp4")
        var relinked = RelinkedArtifacts()
        relinked.record(old, as: moved, versionID: version)

        func result(_ artifacts: [LibraryArtifact], version: UUID, missing: Set<String>) -> [LibraryArtifact] {
            relinked.applied(to: artifacts, versionID: version) { missing.contains($0.relativePath) }
        }
        XCTAssertEqual(result([old, subtitle], version: version, missing: ["a.mp4"]), [moved, subtitle])
        XCTAssertEqual(result([old], version: UUID(), missing: ["a.mp4"]), [old], "Other versions keep their files.")
        XCTAssertEqual(result([old], version: version, missing: []), [old], "A retry wrote the file again.")

        relinked.record(moved, as: movedAgain, versionID: version)
        let missing: Set<String> = ["a.mp4", "Talks/a.mp4"]
        XCTAssertEqual(result([old, subtitle], version: version, missing: missing), [movedAgain, subtitle])
        XCTAssertEqual(result([moved], version: version, missing: missing), [movedAgain])
    }

    func testACommandOnlyCountsAsAnsweredByItsOwnSheet() {
        let find = AppWorkspaceCommand.findVideosOnDiskRequested
        let restore = AppWorkspaceCommand.restoreFromBackupRequested
        XCTAssertTrue(LibraryWorkspaceModel.isSheetOpen(for: find, recovery: true, backups: false))
        XCTAssertFalse(LibraryWorkspaceModel.isSheetOpen(for: find, recovery: false, backups: true))
        XCTAssertTrue(LibraryWorkspaceModel.isSheetOpen(for: restore, recovery: false, backups: true))
        XCTAssertFalse(LibraryWorkspaceModel.isSheetOpen(for: restore, recovery: true, backups: false))
    }

    func testUndoNeverReplacesARecordThatCameBack() async throws {
        let store = LibraryStore(directory: directory)
        let item = MoongateCore.LibraryItem(title: "Video")
        try await store.upsert(item)
        let possiblyRemoved = try await store.remove(itemID: item.id)
        let removed = try XCTUnwrap(possiblyRemoved)

        try await store.insertIfAbsent(removed)
        try await store.setNote("Later", itemID: item.id)
        try await store.insertIfAbsent(removed)

        let items = try await store.load().items
        XCTAssertEqual(items.map(\.id), [item.id])
        XCTAssertEqual(items.first?.note, "Later")
    }

    // MARK: Privacy

    func testEveryWriteScrubsWhatReadingScrubs() async throws {
        let original = libraryWithUnsafeText()
        try write(original)
        let before = try Data(contentsOf: fileURL)
        let store = LibraryStore(directory: directory)

        _ = try await store.load()
        XCTAssertEqual(try Data(contentsOf: fileURL), before, "Reading never writes.")

        // The write is about something else entirely.
        try await store.upsert(LibraryItem(title: "New"))

        var expected = items(in: original)[0]
        var saved = items(in: try read())[0]
        let attention = "versions[0].processing.attention"
        XCTAssertEqual(try differingPaths(expected, saved), [
            "source", "thumbnail.urlString", "\(attention).title", "\(attention).summary",
        ])
        XCTAssertEqual(saved["source"] as? String, "https://example.com/v/1")
        XCTAssertEqual((saved["thumbnail"] as? Object)?["urlString"] as? String, "https://img.example.com/t.png")
        XCTAssertEqual((saved["thumbnail"] as? Object)?["width"] as? Int, 320)
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        for secret in ["sk-live-secret", "hunter2", "token=", "/Users/july"] {
            XCTAssertFalse(text.contains(secret), secret)
        }
        XCTAssertTrue(text.contains("处理未完成，可重试。"))

        // Once clean, the next write changes nothing more.
        expected = saved
        try await store.upsert(LibraryItem(title: "Another"))
        saved = items(in: try read())[0]
        XCTAssertEqual(try differingPaths(expected, saved), [])
    }

    func testRestoredAndUndoneRecordsAreScrubbedToo() async throws {
        try write(libraryWithUnsafeText(), name: "library.old.json")
        let store = LibraryStore(directory: directory)
        try await store.importBackup(at: directory.appendingPathComponent("library.old.json"))
        XCTAssertFalse(try String(contentsOf: fileURL, encoding: .utf8).contains("sk-live-secret"))

        try write(libraryWithUnsafeText())
        let possiblyRemoved = try await store.remove(itemID: try XCTUnwrap(UUID(uuidString: itemA)))
        try await store.upsert(try XCTUnwrap(possiblyRemoved))
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains("sk-live-secret"))
        XCTAssertTrue(text.contains("xAttention"))
    }

    func testAllOwnedSummariesRoundTripUnchanged() async throws {
        let summaries: [String?] = [
            nil, "本地字幕识别尚未准备好。", "云端字幕识别尚未准备好。", "请登录 example.com 后重试。",
        ]
        let attentions = ProcessingAttentionKind.allCases.flatMap { kind in
            summaries.map { summary in
                ProcessingAttention(
                    kind: kind, summary: summary, primaryAction: .retry, stage: .recovery,
                    occurredAt: Date(timeIntervalSinceReferenceDate: 1)
                )
            }
        }
        let libraryItems = attentions.map { attention in
            LibraryItem(
                title: "Video",
                source: LibrarySourceDescriptor(urlString: "https://example.com/视频/a b?x=1"),
                versions: [LibraryVersion(number: 1, processing: ProcessingSummary(
                    state: .failed, stage: .recovery, progress: 0, attention: attention
                ))]
            )
        }
        var original = try LibraryDocument.encodedObject(LibraryEnvelope(items: libraryItems))
        original["schemaVersion"] = 3
        try write(original)

        let store = LibraryStore(directory: directory)
        try await store.save(try await store.load())
        XCTAssertEqual(try differingPaths(original, read()), ["schemaVersion"])
    }

    func testRestoreIntoAMissingLibrary() async throws {
        try write(library(items: [item(id: itemA)]), name: "library.old.json")
        let store = LibraryStore(directory: directory)
        let count = try await store.importBackup(at: directory.appendingPathComponent("library.old.json"))
        XCTAssertEqual(count, 1)
        XCTAssertEqual(items(in: try read()).map { $0["id"] as? String }, [itemA])
    }

    func testRestoreRefusesUnreadableBackupsAndOtherFiles() async throws {
        try write(library(items: [item(id: itemA)]))
        try Data("broken".utf8).write(to: directory.appendingPathComponent("library.broken.json"))
        let before = try Data(contentsOf: fileURL)
        let store = LibraryStore(directory: directory)
        for name in ["library.broken.json", "library.json", "other.json"] {
            do {
                _ = try await store.importBackup(at: directory.appendingPathComponent(name))
                XCTFail("\(name) is not a usable backup")
            } catch {
                XCTAssertEqual(error as? LibraryStoreError, .unreadableBackup, name)
            }
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), before)
    }

    func testImportRecoveredSkipsPathsOfUnreadableRecords() async throws {
        try write(library(items: [
            ["id": itemA, "versions": [["artifacts": [["relativePath": "hidden.mp4"]]]]],
        ]))
        let store = LibraryStore(directory: directory)
        let count = try await store.importRecovered([
            LibraryRecoveredCandidate(title: "hidden", relativePath: "hidden.mp4", size: nil, modifiedAt: nil),
        ])
        let paths = try await store.knownArtifactPaths()
        XCTAssertEqual(count, 0)
        XCTAssertEqual(paths, ["hidden.mp4"])
    }

    // MARK: Concurrent changes

    func testMutateNeverLosesAChangeSavedByAnotherCaller() async throws {
        let store = LibraryStore(directory: directory)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0 ..< 30 {
                group.addTask {
                    try await store.mutate { $0.items.append(LibraryItem(title: "\(index)")) }
                }
            }
            try await group.waitForAll()
        }
        let loaded = try await store.load()
        XCTAssertEqual(Set(loaded.items.map(\.title)).count, 30)
    }

    func testMutateWithoutAChangeDoesNotWrite() async throws {
        try write(library(items: [item(id: itemA)]))
        let before = try Data(contentsOf: fileURL)
        try await LibraryStore(directory: directory).mutate { _ in }
        XCTAssertEqual(try Data(contentsOf: fileURL), before)
        XCTAssertEqual(try fileNames(), ["library.json"])
    }

    func testLargeLibraryStaysFastToSave() async throws {
        try write(library(items: (0 ..< 1_000).map { index in
            item(id: UUID().uuidString, versions: [version(artifacts: [artifact(path: "\(index).mp4")])])
        } + [["id": itemA, "title": 1]]))
        let store = LibraryStore(directory: directory)
        var loaded = try await store.load()
        loaded.items[500].title = "Changed"
        let start = Date()
        try await store.save(loaded)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertEqual(items(in: try read()).count, 1_001)
    }

    // MARK: A real file, on request

    /// `MOONGATE_LIBRARY_FIXTURE=<path> swift test --filter testRealLibraryFixtureRoundTrip`
    ///
    /// Works on a copy in a temporary directory and prints only the JSON key
    /// paths that differ. Values are never printed.
    func testRealLibraryFixtureRoundTrip() async throws {
        guard let path = ProcessInfo.processInfo.environment["MOONGATE_LIBRARY_FIXTURE"], !path.isEmpty else {
            throw XCTSkip("Set MOONGATE_LIBRARY_FIXTURE to check a real library file.")
        }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: fileURL)
        let original = try read()

        let store = LibraryStore(directory: directory)
        try await store.save(try await store.load())

        let damaged = await store.damagedFileURL
        XCTAssertNil(damaged, "The file could not be decoded at all.")
        let unreadable = await store.unreadableItemCount
        XCTAssertEqual(unreadable, 0, "Some items could not be read; they were kept as they are.")
        let differences = try differingPaths(original, read())
        print("Differing key paths: \(differences.sorted())")
        XCTAssertTrue(differences.isSubset(of: ["schemaVersion"]), "More than the schema version changed.")
    }

    // MARK: Fixtures

    private func library(items: [Object]) -> Object {
        ["folders": [Any](), "schemaVersion": 3, "items": items]
    }

    private func item(id: String, versions: [Object] = []) -> Object {
        ["id": id, "title": "Video", "createdAt": 782_345_678.123456, "updatedAt": 782_345_679.5, "versions": versions]
    }

    private func version(number: Int = 1, state: String = "completed", artifacts: [Object] = []) -> Object {
        [
            "id": UUID().uuidString,
            "number": number,
            "createdAt": 782_345_678.123456,
            "processing": [
                "state": state,
                "stage": "complete",
                "progress": 1,
                "actualModels": Object(),
                "configuration": ["outputFormat": "original"],
                "updatedAt": 782_345_679.25,
            ] as Object,
            "artifacts": artifacts,
        ]
    }

    private func artifact(path: String) -> Object {
        ["id": UUID().uuidString, "role": "video", "relativePath": path]
    }

    private func candidate(_ path: String) -> LibraryRecoveredCandidate {
        LibraryRecoveredCandidate(
            title: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent,
            relativePath: path,
            size: 10,
            modifiedAt: Date(timeIntervalSinceReferenceDate: 782_345_678.123456)
        )
    }

    private func libraryWithUnsafeText() -> Object {
        var object = items(in: libraryWithUnknownFields())[0]
        object["source"] = "https://july:hunter2@example.com/v/1?token=abc#t"
        object["thumbnail"] = ["urlString": "https://img.example.com/t.png?token=abc", "width": 320] as Object
        var versions = object["versions"] as! [Object]
        var processing = versions[0]["processing"] as! Object
        var attention = processing["attention"] as! Object
        attention["title"] = "Failed in /Users/july/Movies"
        attention["summary"] = "HTTP 401 Authorization: Bearer sk-live-secret /Users/july/private.mov"
        processing["attention"] = attention
        versions[0]["processing"] = processing
        object["versions"] = versions
        return library(items: [object])
    }

    private func libraryWithUnknownFields() -> Object {
        [
            "schemaVersion": 3,
            "folders": [["id": "F1", "name": "Folder"]],
            "xEnvelope": ["deep": [["a": NSNull()]]],
            "tags": [["id": UUID().uuidString, "name": "Tech", "xTag": "blue"]],
            "items": [[
                "id": itemA,
                "title": "Video",
                "source": "https://example.com/v/1",
                "createdAt": 1.5,
                "updatedAt": 2.5,
                "xItem": ["nested": [1, 2, 3]],
                "versions": [[
                    "id": UUID().uuidString,
                    "number": 1,
                    "createdAt": 1.5,
                    "xVersion": true,
                    "processing": [
                        "state": "failed",
                        "stage": "download",
                        "progress": 0.5,
                        "updatedAt": 2.5,
                        "xProcessing": "p",
                        "actualModels": ["translation": "m", "xModels": 1.25] as Object,
                        "configuration": ["quality": "1080p", "xConfiguration": 1] as Object,
                        "attention": [
                            "kind": "processingFailed",
                            "title": "处理失败",
                            "summary": "处理未完成，可重试。",
                            "primaryAction": "retry",
                            "stage": "download",
                            "occurredAt": 2.5,
                            "xAttention": ["why"],
                        ] as Object,
                    ] as Object,
                    "artifacts": [[
                        "id": UUID().uuidString, "role": "video", "relativePath": "v.mp4", "xArtifact": "sha",
                    ]],
                ] as Object],
            ] as Object],
        ]
    }

    private func itemWithUnknownEnumValues() -> Object {
        var object = item(id: itemA, versions: [version(state: "archived", artifacts: [artifact(path: "a.mp4")])])
        var versions = object["versions"] as! [Object]
        var processing = versions[0]["processing"] as! Object
        processing["stage"] = "uploading"
        processing["attention"] = [
            "kind": "quotaExceeded", "title": "Quota", "summary": "A newer summary",
            "primaryAction": "upgrade", "stage": "uploading", "occurredAt": 3.5,
        ] as Object
        versions[0]["processing"] = processing
        var artifacts = versions[0]["artifacts"] as! [Object]
        artifacts[0]["role"] = "chapterList"
        versions[0]["artifacts"] = artifacts
        object["versions"] = versions
        return object
    }

    // MARK: Helpers

    private func write(_ object: Object, name: String = "library.json") throws {
        try JSONSerialization.data(withJSONObject: object).write(to: directory.appendingPathComponent(name))
    }

    private func read() throws -> Object {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? Object)
    }

    private func items(in library: Object) -> [Object] {
        library["items"] as? [Object] ?? []
    }

    private func fileNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    /// Key paths whose parsed values differ or that exist on one side only.
    private func differingPaths(_ lhs: Any, _ rhs: Any, at path: String = "") throws -> Set<String> {
        if let lhs = lhs as? Object, let rhs = rhs as? Object {
            var result = Set<String>()
            for key in Set(lhs.keys).union(rhs.keys) {
                let keyPath = path.isEmpty ? key : "\(path).\(key)"
                if let left = lhs[key], let right = rhs[key] {
                    result.formUnion(try differingPaths(left, right, at: keyPath))
                } else {
                    result.insert(keyPath)
                }
            }
            return result
        }
        if let lhs = lhs as? [Any], let rhs = rhs as? [Any] {
            guard lhs.count == rhs.count else { return [path] }
            return try zip(lhs, rhs).enumerated().reduce(into: Set<String>()) { result, element in
                result.formUnion(try differingPaths(element.element.0, element.element.1, at: "\(path)[\(element.offset)]"))
            }
        }
        return (lhs as? NSObject)?.isEqual(rhs as? NSObject) == true ? [] : [path]
    }
}
