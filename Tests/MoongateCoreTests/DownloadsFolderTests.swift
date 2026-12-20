import Foundation
import XCTest
@testable import Moongate
@testable import MoongateCore

/// M5: a changeable downloads folder. New downloads and imports go to the chosen
/// folder; everything already in the library keeps resolving in the folder it was
/// made in; the settings key is new and optional so older and Windows readers ignore it.
@MainActor
final class DownloadsFolderTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("downloads-folder-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        let readOnly = directory.appendingPathComponent("ReadOnly")
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnly.path)
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Settings key

    func testTheFolderKeyIsOptionalAndOnlyWrittenWhenAFolderIsChosen() throws {
        let unset = AppSettings()
        XCTAssertNil(unset.downloadsFolderPath)
        let unsetJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(unset)) as? [String: Any])
        XCTAssertNil(unsetJSON["downloadsFolderPath"], "Unset leaves the file as older builds wrote it")

        // A file from an older Mac build or from Windows has no key: the default applies.
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"maxConcurrentDownloads": 2}"#.utf8))
        XCTAssertNil(old.downloadsFolderPath)
        let fallback = directory.appendingPathComponent("Default", isDirectory: true)
        XCTAssertEqual(DownloadsFolder.current(for: old, defaultURL: fallback), fallback)

        var chosen = AppSettings()
        chosen.downloadsFolderPath = "/Volumes/Media/Moongate"
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(chosen))
        XCTAssertEqual(decoded.downloadsFolderPath, "/Volumes/Media/Moongate")
        XCTAssertEqual(DownloadsFolder.current(for: decoded, defaultURL: fallback).path, "/Volumes/Media/Moongate")

        // A broken value (wrong type, relative path) falls back to the default instead of failing the file.
        let wrongType = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"downloadsFolderPath": 3}"#.utf8))
        XCTAssertNil(wrongType.downloadsFolderPath)
        var relative = AppSettings()
        relative.downloadsFolderPath = "Movies/Moongate"
        XCTAssertEqual(DownloadsFolder.current(for: relative, defaultURL: fallback), fallback)
    }

    func testChoosingTheDefaultFolderStoresNothing() {
        let fallback = directory.appendingPathComponent("Default", isDirectory: true)
        XCTAssertNil(DownloadsFolder.storedPath(for: fallback, defaultURL: fallback))
        XCTAssertNil(DownloadsFolder.storedPath(for: URL(fileURLWithPath: fallback.path + "/"), defaultURL: fallback))
        let other = directory.appendingPathComponent("Chosen", isDirectory: true)
        XCTAssertEqual(DownloadsFolder.storedPath(for: other, defaultURL: fallback), other.path)
    }

    // MARK: Validation

    func testAMissingFolderIsCreatedAndAnExistingWritableOneAccepted() throws {
        let missing = directory.appendingPathComponent("New/Nested", isDirectory: true)
        XCTAssertEqual(try DownloadsFolder.validate(missing, reserved: []).get().path, missing.path)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: missing.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: missing.path), [],
                       "The write check leaves nothing behind")

        XCTAssertEqual(try DownloadsFolder.validate(directory, reserved: []).get().path, directory.path)
    }

    func testAFileIsNotAFolder() throws {
        let file = directory.appendingPathComponent("video.mp4")
        try Data().write(to: file)
        XCTAssertEqual(DownloadsFolder.validate(file, reserved: []), .failure(.notAFolder))
    }

    func testAReadOnlyFolderIsRefusedAndOneThatCannotBeMadeToo() throws {
        let readOnly = directory.appendingPathComponent("ReadOnly", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnly, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnly.path)
        XCTAssertEqual(DownloadsFolder.validate(readOnly, reserved: []), .failure(.notWritable))
        XCTAssertEqual(DownloadsFolder.validate(readOnly.appendingPathComponent("Inside"), reserved: []),
                       .failure(.cannotCreate))
    }

    func testTheAppItsSupportFolderAndTheDiskTopAreRefusedBeforeAnythingIsCreated() throws {
        let app = directory.appendingPathComponent("Moongate.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let inside = app.appendingPathComponent("Contents/Downloads", isDirectory: true)

        XCTAssertEqual(DownloadsFolder.validate(app, reserved: [app]), .failure(.reserved))
        XCTAssertEqual(DownloadsFolder.validate(inside, reserved: [app]), .failure(.reserved))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inside.path), "A refused choice leaves no folder behind")
        XCTAssertEqual(DownloadsFolder.validate(URL(fileURLWithPath: "/"), reserved: []), .failure(.reserved))

        // A link pointing into a reserved place is refused too.
        let link = directory.appendingPathComponent("Shortcut")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app)
        XCTAssertEqual(DownloadsFolder.validate(link, reserved: [app]), .failure(.reserved))

        // A sibling whose name only starts the same is fine.
        let sibling = directory.appendingPathComponent("Moongate.app-videos", isDirectory: true)
        XCTAssertNoThrow(try DownloadsFolder.validate(sibling, reserved: [app]).get())

        // The real reserved list covers the support folder (settings, library, components).
        XCTAssertTrue(DownloadsFolder.reservedLocations.contains(AppSettings.supportDirectory))
    }

    func testAFolderInsideTheDefaultOneOrHoldingItIsRefused() throws {
        let downloads = directory.appendingPathComponent("Downloads", isDirectory: true)
        let fallback = downloads.appendingPathComponent("Moongate", isDirectory: true)
        try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)

        // Inside the default folder: refused before anything is made.
        let inside = fallback.appendingPathComponent("Mine", isDirectory: true)
        XCTAssertEqual(DownloadsFolder.validate(inside, reserved: [], defaultURL: fallback), .failure(.overlapsDefault))
        XCTAssertFalse(FileManager.default.fileExists(atPath: inside.path), "A refused choice leaves no folder behind")
        // Holding it: ~/Downloads, and the home folder above it.
        XCTAssertEqual(DownloadsFolder.validate(downloads, reserved: [], defaultURL: fallback), .failure(.overlapsDefault))
        XCTAssertEqual(DownloadsFolder.validate(directory, reserved: [], defaultURL: fallback), .failure(.overlapsDefault))
        // A link that leads inside it is refused too.
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let link = directory.appendingPathComponent("Shortcut")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: inside)
        XCTAssertEqual(DownloadsFolder.validate(link, reserved: [], defaultURL: fallback), .failure(.overlapsDefault))

        // The default folder itself, and a sibling whose name only starts the same, are fine.
        XCTAssertEqual(try DownloadsFolder.validate(fallback, reserved: [], defaultURL: fallback).get().path, fallback.path)
        let sibling = downloads.appendingPathComponent("Moongate Videos", isDirectory: true)
        XCTAssertNoThrow(try DownloadsFolder.validate(sibling, reserved: [], defaultURL: fallback).get())

        // Before the default folder exists, its parent is still refused.
        let unmade = directory.appendingPathComponent("Fresh/Downloads/Moongate", isDirectory: true)
        XCTAssertEqual(
            DownloadsFolder.validate(directory.appendingPathComponent("Fresh", isDirectory: true), reserved: [], defaultURL: unmade),
            .failure(.overlapsDefault)
        )
    }

    func testAStoredFolderIsCheckedAgainBeforeNewWork() throws {
        let fallback = directory.appendingPathComponent("Default", isDirectory: true)
        try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        func choice(_ path: String?, reserved: [URL] = []) -> (folder: URL, unavailable: URL?) {
            var settings = AppSettings()
            settings.downloadsFolderPath = path
            return DownloadsFolder.folderForNewWork(settings: settings, reserved: reserved, defaultURL: fallback)
        }

        // Nothing chosen: the default folder, nothing to say.
        XCTAssertEqual(choice(nil).folder, fallback)
        XCTAssertNil(choice(nil).unavailable)

        // A usable chosen folder is used.
        let chosen = directory.appendingPathComponent("Chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        XCTAssertEqual(choice(chosen.path).folder, chosen)
        XCTAssertNil(choice(chosen.path).unavailable)

        // An unplugged drive: falls back, names the folder, and makes nothing.
        let unplugged = directory.appendingPathComponent("Volumes/Ext/Moongate", isDirectory: true)
        let gone = choice(unplugged.path)
        XCTAssertEqual(gone.folder, fallback)
        XCTAssertEqual(gone.unavailable, unplugged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unplugged.path), "The check before new work never makes folders")

        // A file where the folder was, a read-only folder, a hand-edited reserved or nested path.
        let file = directory.appendingPathComponent("NotAFolder")
        try Data().write(to: file)
        XCTAssertEqual(choice(file.path).folder, fallback)
        let readOnly = directory.appendingPathComponent("ReadOnly", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnly, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnly.path)
        XCTAssertEqual(choice(readOnly.path).unavailable, readOnly)
        XCTAssertEqual(choice(chosen.path, reserved: [chosen]).unavailable, chosen)
        let nested = fallback.appendingPathComponent("Mine", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        XCTAssertEqual(choice(nested.path).folder, fallback)
        XCTAssertEqual(choice(directory.path).folder, fallback, "A stored folder holding the default one is not used")
    }

    func testRevealOfMovedCustomFolderNeitherRecreatesItNorOpensTheDefault() throws {
        let fallback = directory.appendingPathComponent("Default", isDirectory: true)
        let custom = directory.appendingPathComponent("Choice/Videos", isDirectory: true)
        let elsewhere = directory.appendingPathComponent("Elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: custom.deletingLastPathComponent(), to: elsewhere)
        var settings = AppSettings()
        settings.downloadsFolderPath = custom.path

        let before = DownloadsFolder.folderForNewWork(settings: settings, reserved: [], defaultURL: fallback)
        XCTAssertEqual(before.folder, fallback)
        XCTAssertEqual(before.unavailable, custom)
        for _ in 0..<3 {
            XCTAssertEqual(DownloadsFolder.revealDecision(for: settings, defaultURL: fallback), .chosenUnavailable)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: custom.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: custom.deletingLastPathComponent().path))
        XCTAssertEqual(settings.downloadsFolderPath, custom.path)
        let after = DownloadsFolder.folderForNewWork(settings: settings, reserved: [], defaultURL: fallback)
        XCTAssertEqual(after.folder, before.folder)
        XCTAssertEqual(after.unavailable, before.unavailable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere.appendingPathComponent("Videos").path))
    }

    func testRevealUsesAnExistingDirectoryWithoutCreatingAnAbsentDefault() throws {
        let fallback = directory.appendingPathComponent("Default", isDirectory: true)
        var settings = AppSettings()
        XCTAssertEqual(DownloadsFolder.revealDecision(for: settings, defaultURL: fallback), .defaultUnavailable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fallback.path))

        try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: false)
        XCTAssertEqual(DownloadsFolder.revealDecision(for: settings, defaultURL: fallback), .show(fallback))

        let custom = directory.appendingPathComponent("Custom", isDirectory: true)
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: custom.path)
        settings.downloadsFolderPath = custom.path
        XCTAssertEqual(DownloadsFolder.revealDecision(for: settings, defaultURL: fallback), .show(custom),
                       "Read-only storage is still fine to show in Finder")

        let file = directory.appendingPathComponent("Regular File")
        try Data([0x2A]).write(to: file)
        settings.downloadsFolderPath = file.path
        XCTAssertEqual(DownloadsFolder.revealDecision(for: settings, defaultURL: fallback), .chosenUnavailable)
        XCTAssertEqual(try Data(contentsOf: file), Data([0x2A]))

        settings.downloadsFolderPath = "relative/invalid"
        XCTAssertEqual(DownloadsFolder.revealDecision(for: settings, defaultURL: fallback), .chosenUnavailable,
                       "A bad configured value doesn't silently show the healthy default")
    }

    func testTheRevealNoticesAreDifferentAndLocalized() {
        for language in [AppLanguage.en, .zhHans, .zhHant] {
            let localizer = Localizer(language: language)
            let unavailable = L.Settings.downloadsFolderDefaultUnavailable
            let chosen = L.Settings.downloadsFolderChosenUnavailable
            XCTAssertNotEqual(localizer.t(unavailable), unavailable)
            XCTAssertNotEqual(localizer.t(chosen), chosen)
            XCTAssertNotEqual(localizer.t(unavailable), localizer.t(chosen))
        }
    }

    func testTheSaveLocationNoticeNamesTheFolderInEveryLanguage() {
        for language in [AppLanguage.en, .zhHans, .zhHant] {
            let text = Localizer(language: language).t(L.Download.noticeSaveLocationUnavailable, "~/Ext")
            XCTAssertTrue(text.contains("~/Ext"), text)
            XCTAssertFalse(text.contains("\n"), text)
        }
    }

    func testNestedFoldersAreMeasuredAndScannedOnce() throws {
        let downloads = directory.appendingPathComponent("Downloads", isDirectory: true)
        let fallback = downloads.appendingPathComponent("Moongate", isDirectory: true)
        let inside = fallback.appendingPathComponent("Mine", isDirectory: true)
        let other = directory.appendingPathComponent("Other", isDirectory: true)
        for folder in [inside, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        XCTAssertEqual(DownloadsFolder.libraryFolders(current: fallback, defaultURL: fallback), [fallback])
        XCTAssertEqual(DownloadsFolder.libraryFolders(current: inside, defaultURL: fallback), [fallback])
        XCTAssertEqual(DownloadsFolder.libraryFolders(current: downloads, defaultURL: fallback), [fallback],
                       "A chosen ~/Downloads is never walked as a whole")
        XCTAssertEqual(DownloadsFolder.libraryFolders(current: other, defaultURL: fallback), [fallback, other])
    }

    func testRecoveryNeverOffersAVideoTheLibraryHasUnderAnotherFolder() async throws {
        let downloads = directory.appendingPathComponent("Downloads", isDirectory: true)
        let fallback = downloads.appendingPathComponent("Moongate", isDirectory: true)
        let mine = fallback.appendingPathComponent("Mine", isDirectory: true)
        for url in [fallback.appendingPathComponent("a.mp4"), mine.appendingPathComponent("x.mp4"),
                    mine.appendingPathComponent("y.mp4"), downloads.appendingPathComponent("holiday.mp4")] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        let store = LibraryStore(directory: directory.appendingPathComponent("Support", isDirectory: true))
        // In the library: a.mp4 in the default folder, x.mp4 recorded under the nested folder.
        let inDefault = try await store.discoverLegacyDownloads(at: fallback).filter { $0.relativePath == "a.mp4" }
        let inMine = try await store.discoverLegacyDownloads(at: mine, rootPath: mine.path).filter { $0.relativePath == "x.mp4" }
        _ = try await store.importRecovered(inDefault + inMine)
        let known = try await store.knownArtifactLocations()

        // Chosen folder inside the default one: both scans see Mine/x.mp4 and Mine/y.mp4.
        let nestedScan = try await store.discoverLegacyDownloads(at: fallback)
            + store.discoverLegacyDownloads(at: mine, rootPath: mine.path)
        let nestedOffer = DownloadsFolder.videosMissingFromLibrary(nestedScan, knownLocations: known, defaultURL: fallback)
        XCTAssertEqual(nestedOffer.map(\.relativePath), ["y.mp4"], "x.mp4 is in the library; y.mp4 is offered once")
        XCTAssertEqual(nestedOffer.first?.rootPath, mine.path, "Recorded under the innermost folder")

        // Chosen folder holding the default one: Moongate/a.mp4 is the library's a.mp4.
        let holdingScan = try await store.discoverLegacyDownloads(at: fallback)
            + store.discoverLegacyDownloads(at: downloads, rootPath: downloads.path)
        let holdingOffer = DownloadsFolder.videosMissingFromLibrary(holdingScan, knownLocations: known, defaultURL: fallback)
        let names = holdingOffer.map { ($0.relativePath as NSString).lastPathComponent }
        XCTAssertFalse(names.contains("a.mp4"))
        XCTAssertFalse(names.contains("x.mp4"))
        XCTAssertEqual(names.filter { $0 == "y.mp4" }.count, 1)
        XCTAssertTrue(names.contains("holiday.mp4"), "Unrelated videos there are still new")

        // Importing what is offered adds no second item for a file the library has.
        let before = try await store.load().items.count
        _ = try await store.importRecovered(nestedOffer)
        let after = try await store.load().items.count
        XCTAssertEqual(after, before + 1)
    }

    func testEveryProblemHasItsOwnOneLineMessage() {
        let keys = [DownloadsFolder.Problem.cannotCreate, .notAFolder, .notWritable, .reserved, .overlapsDefault]
            .map(SettingsView.messageKey(for:))
        XCTAssertEqual(Set(keys).count, 5)
        let localizer = Localizer(language: .zhHans)
        for key in keys {
            let text = localizer.t(key)
            XCTAssertFalse(text.isEmpty)
            XCTAssertFalse(text.contains("\n"), text)
            XCTAssertNotEqual(text, key, "Missing translation for \(key)")
        }
    }

    // MARK: New downloads

    func testNewDownloadsGoToTheChosenFolder() {
        let fallback = directory.appendingPathComponent("Default", isDirectory: true)
        let chosen = directory.appendingPathComponent("Chosen", isDirectory: true)
        var settings = AppSettings()
        XCTAssertEqual(
            ViewModel.destinationDirectory(forTitle: "Trip", multiFile: false,
                                           root: DownloadsFolder.current(for: settings, defaultURL: fallback)),
            fallback
        )

        settings.downloadsFolderPath = chosen.path
        let root = DownloadsFolder.current(for: settings, defaultURL: fallback)
        XCTAssertEqual(ViewModel.destinationDirectory(forTitle: "Trip", multiFile: false, root: root), root)
        XCTAssertEqual(
            ViewModel.destinationDirectory(forTitle: "Trip: Day/1", multiFile: true, root: root),
            chosen.appendingPathComponent("Trip  Day 1", isDirectory: true).standardizedFileURL
        )
    }

    func testAnImportIntoTheChosenFolderRecordsThatFolder() throws {
        let chosen = directory.appendingPathComponent("Chosen", isDirectory: true)
        let clone = chosen.appendingPathComponent("Trip/Trip.mp4")
        try FileManager.default.createDirectory(at: clone.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: clone)

        let item = try LocalVideoImport.libraryItem(
            clone: clone, root: chosen, title: "Trip", itemID: UUID(), versionID: UUID(),
            configuration: nil, rootPath: chosen.path
        )
        let version = try XCTUnwrap(item.latestVersion)
        XCTAssertEqual(version.rootPath, chosen.path)
        XCTAssertEqual(version.artifacts.first?.relativePath, "Trip/Trip.mp4")
        XCTAssertEqual(LibraryFileLocation.url(for: version.artifacts[0], root: version.root(default: directory)), clone)
    }

    // MARK: Existing items

    func testExistingItemsKeepResolvingInTheDefaultFolderAfterTheChoiceChanges() throws {
        // A record written before M5 has no rootPath and stays relative to the default folder.
        let fallback = directory.appendingPathComponent("Default", isDirectory: true)
        let old = LibraryVersion(number: 1, processing: completed(), artifacts: [
            try LibraryArtifact(role: .video, relativePath: "Old/Old.mp4"),
        ])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        XCTAssertNil(json["rootPath"], "Default-folder versions are written exactly as before")
        let decoded = try JSONDecoder().decode(LibraryVersion.self, from: JSONEncoder().encode(old))
        XCTAssertNil(decoded.rootPath)

        var settings = AppSettings()
        settings.downloadsFolderPath = directory.appendingPathComponent("Chosen").path
        XCTAssertNotEqual(DownloadsFolder.current(for: settings, defaultURL: fallback), fallback)
        XCTAssertEqual(decoded.root(default: fallback), fallback)
        XCTAssertEqual(LibraryFileLocation.url(for: decoded.artifacts[0], root: decoded.root(default: fallback)),
                       fallback.appendingPathComponent("Old/Old.mp4"))
    }

    func testArtifactsResolveInTheirVersionsOwnFolder() throws {
        let fallback = directory.appendingPathComponent("Default", isDirectory: true)
        let chosen = directory.appendingPathComponent("Chosen", isDirectory: true)
        for root in [fallback, chosen] {
            for name in ["Trip/Trip.mp4", "Trip/Trip.en.srt"] {
                let url = root.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try "1\n00:00:00,000 --> 00:00:01,000\nHi\n".write(to: url, atomically: true, encoding: .utf8)
            }
        }
        let video = try LibraryArtifact(role: .video, relativePath: "Trip/Trip.mp4")
        let subtitle = try LibraryArtifact(role: .sourceSubtitle, relativePath: "Trip/Trip.en.srt")
        let inChosen = MoongateCore.LibraryItem(title: "Trip", versions: [
            LibraryVersion(number: 1, processing: completed(), artifacts: [video, subtitle], rootPath: chosen.path),
        ])
        let inDefault = MoongateCore.LibraryItem(title: "Trip", versions: [
            LibraryVersion(number: 1, processing: completed(), artifacts: [video, subtitle]),
        ])

        let plan = { (item: MoongateCore.LibraryItem) in
            BurnedExportPlan.make(item: item, root: fallback, available: { _ in .max }, volume: { _ in "disk" })
        }
        XCTAssertEqual(try plan(inChosen).get().video, chosen.appendingPathComponent("Trip/Trip.mp4"))
        XCTAssertEqual(try plan(inDefault).get().video, fallback.appendingPathComponent("Trip/Trip.mp4"))

        // Removing an older version deletes files in its own folder, never the other one's.
        let twoFolders = MoongateCore.LibraryItem(title: "Trip", versions: [
            LibraryVersion(number: 1, processing: completed(), artifacts: [
                try LibraryArtifact(role: .video, relativePath: "Trip/Trip.mp4"),
            ], createdAt: Date(timeIntervalSince1970: 1)),
            LibraryVersion(number: 2, processing: completed(), artifacts: [
                try LibraryArtifact(role: .video, relativePath: "Trip/Trip.mp4"),
            ], createdAt: Date(timeIntervalSince1970: 2), rootPath: chosen.path),
        ])
        let removal = try XCTUnwrap(LibraryFileList.plan(.version(twoFolders.versions[0].id), in: twoFolders, root: fallback))
        XCTAssertEqual(removal.files, [fallback.appendingPathComponent("Trip/Trip.mp4")])
    }

    // MARK: Recovery

    func testRecoveryKeepsTheSameRelativePathInTwoFoldersApart() async throws {
        let fallback = directory.appendingPathComponent("Default", isDirectory: true)
        let chosen = directory.appendingPathComponent("Chosen", isDirectory: true)
        for root in [fallback, chosen] {
            let url = root.appendingPathComponent("Trip/Trip.mp4")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        let store = LibraryStore(directory: directory.appendingPathComponent("Support", isDirectory: true))

        let found = try await store.discoverLegacyDownloads(at: fallback)
            + store.discoverLegacyDownloads(at: chosen, rootPath: chosen.path)
        XCTAssertEqual(found.count, 2)
        XCTAssertEqual(Set(found.map(\.id)).count, 2)

        let imported = try await store.importRecovered(found)
        XCTAssertEqual(imported, 2)
        let importedAgain = try await store.importRecovered(found)
        XCTAssertEqual(importedAgain, 0, "Importing again changes nothing")

        let items = try await store.load().items
        XCTAssertEqual(Set(items.compactMap { $0.latestVersion?.rootPath }), [chosen.path])
        XCTAssertEqual(items.filter { $0.latestVersion?.rootPath == nil }.count, 1)
        let known = try await store.knownArtifactLocations()
        XCTAssertTrue(known.contains("Trip/Trip.mp4"))
        XCTAssertTrue(known.contains(LibraryDocument.locationKey(rootPath: chosen.path, relativePath: "Trip/Trip.mp4")))

        // The folder survives a save and reload.
        let reloaded = try await LibraryStore(directory: directory.appendingPathComponent("Support", isDirectory: true)).load()
        XCTAssertEqual(Set(reloaded.items.compactMap { $0.latestVersion?.rootPath }), [chosen.path])
    }

    // MARK: Queue recording folder

    func testATasksRecordingFolderIsLookedUpOncePerChange() {
        var roots = QueueRecordingRoots()
        let id = UUID()
        var lookups = 0
        let key = QueueRecordingRoots.Key(destination: "/d/Trip", versionRoot: nil, chosenFolder: "/d")
        let resolve: () -> (root: URL, cacheable: Bool) = {
            lookups += 1
            return (URL(fileURLWithPath: "/d"), true)
        }
        for _ in 0..<5 { XCTAssertEqual(roots.root(for: id, key: key, resolve: resolve).path, "/d") }
        XCTAssertEqual(lookups, 1, "Progress ticks reuse the answer")

        var moved = key
        moved.chosenFolder = "/e"
        _ = roots.root(for: id, key: moved, resolve: resolve)
        XCTAssertEqual(lookups, 2, "A changed folder looks again")

        // An answer from the growing list of other folders is looked up every time.
        let other = UUID()
        let uncached: () -> (root: URL, cacheable: Bool) = {
            lookups += 1
            return (URL(fileURLWithPath: "/x"), false)
        }
        _ = roots.root(for: other, key: key, resolve: uncached)
        _ = roots.root(for: other, key: key, resolve: uncached)
        XCTAssertEqual(lookups, 4)

        // Finished tasks are forgotten.
        roots.keep(only: [])
        _ = roots.root(for: id, key: moved, resolve: resolve)
        XCTAssertEqual(lookups, 5)
    }

    private func completed() -> ProcessingSummary {
        ProcessingSummary(state: .completed, stage: .complete, progress: 1)
    }
}
