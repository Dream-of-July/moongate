import CoreServices
import Foundation
import MoongateCore
import XCTest
@testable import Moongate

/// Folders left empty by Move to Trash, and videos deleted outside the app.
final class EmptyFolderCleanupTests: XCTestCase {
    private var base: URL!
    private var root: URL!
    /// Stands in for the Trash: files are moved here.
    private var trash: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoongateEmptyFolders-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("Moongate", isDirectory: true)
        trash = base.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    @discardableResult
    private func file(_ relativePath: String, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? root).appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
        return url
    }

    private func moveToTrash(_ urls: [URL]) throws {
        for url in urls {
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString))
        }
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func testNestedFoldersLeftEmptyGoButTheDownloadFolderStays() throws {
        let files = [try file("Show/Episode 1/video.mp4"), try file("Show/Episode 1/video.srt")]
        let folders = EmptyFolderCleanup.candidates(for: files, root: root)
        XCTAssertEqual(folders.count, 2, "The video's folder and the one above it, not the download folder")

        try moveToTrash(files)
        let removed = EmptyFolderCleanup.removeEmptyFolders(folders)

        XCTAssertEqual(removed.count, 2)
        XCTAssertFalse(exists(root.appendingPathComponent("Show")))
        XCTAssertTrue(exists(root), "The download folder itself is never removed")
    }

    func testFinderLeftoversDoNotKeepAFolder() throws {
        let video = try file("Talk/video.mp4")
        try file("Talk/.DS_Store")
        try file("Talk/Icon\r")
        let folders = EmptyFolderCleanup.candidates(for: [video], root: root)

        try moveToTrash([video])
        EmptyFolderCleanup.removeEmptyFolders(folders)

        XCTAssertFalse(exists(root.appendingPathComponent("Talk")))
    }

    func testAFolderWithAnotherFileStays() throws {
        let video = try file("Talk/Part/video.mp4")
        let notes = try file("Talk/notes.txt")
        let folders = EmptyFolderCleanup.candidates(for: [video], root: root)

        try moveToTrash([video])
        let removed = EmptyFolderCleanup.removeEmptyFolders(folders)

        XCTAssertFalse(exists(root.appendingPathComponent("Talk/Part")), "The video's own folder is empty and goes")
        XCTAssertTrue(exists(notes), "A file the person keeps there is never touched")
        XCTAssertEqual(removed.count, 1)
    }

    func testAFolderStillHoldingAVideoFileStays() throws {
        let video = try file("Talk/video.mp4")
        let kept = try file("Talk/video.ass")
        let folders = EmptyFolderCleanup.candidates(for: [video, kept], root: root)

        // Only some of the files moved (for example, one could not).
        try moveToTrash([video])
        XCTAssertEqual(EmptyFolderCleanup.removeEmptyFolders(folders), [])
        XCTAssertTrue(exists(kept))
    }

    func testAnEmptySubfolderSomeoneMadeKeepsItsParent() throws {
        let video = try file("Talk/video.mp4")
        let theirs = root.appendingPathComponent("Talk/Clips", isDirectory: true)
        try FileManager.default.createDirectory(at: theirs, withIntermediateDirectories: true)
        let folders = EmptyFolderCleanup.candidates(for: [video], root: root)

        try moveToTrash([video])
        XCTAssertEqual(EmptyFolderCleanup.removeEmptyFolders(folders), [])
        XCTAssertTrue(exists(theirs), "Only folders the video's files were in are removed")
    }

    func testFilesRightInTheDownloadFolderLeaveNothingToRemove() throws {
        let video = try file("video.mp4")
        XCTAssertEqual(EmptyFolderCleanup.candidates(for: [video], root: root), [])
        try moveToTrash([video])
        XCTAssertTrue(exists(root))
    }

    func testASymlinkedDownloadFolderIsResolvedAndKept() throws {
        let real = base.appendingPathComponent("Disk/Moongate", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = base.appendingPathComponent("Linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let video = try file("Talk/video.mp4", in: link)
        let folders = EmptyFolderCleanup.candidates(for: [video], root: link)
        XCTAssertEqual(folders.count, 1)
        XCTAssertEqual(folders.first?.path, EmptyFolderCleanup.realPath(real.appendingPathComponent("Talk").path))

        try moveToTrash([video])
        EmptyFolderCleanup.removeEmptyFolders(folders)

        XCTAssertFalse(exists(real.appendingPathComponent("Talk")))
        XCTAssertTrue(exists(real), "The real download folder stays")
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path), "The link stays")
    }

    func testAFolderLinkedFromOutsideIsNeverRemoved() throws {
        let outside = base.appendingPathComponent("Elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Talk"), withDestinationURL: outside)
        let video = try file("Talk/video.mp4")
        XCTAssertEqual(EmptyFolderCleanup.candidates(for: [video], root: root), [],
                       "Its real place is outside the download folder")

        try moveToTrash([video])
        XCTAssertTrue(exists(outside))
    }

    func testAFileOutsideTheDownloadFolderGivesNoFolder() throws {
        let video = try file("Elsewhere/video.mp4", in: base)
        XCTAssertEqual(EmptyFolderCleanup.candidates(for: [video], root: root), [])
    }

    func testTwoVideosSharingAFolderLeaveItOnlyWhenBothAreGone() throws {
        let first = try file("Shared/one.mp4")
        let second = try file("Shared/two.mp4")
        let folders = EmptyFolderCleanup.candidates(for: [first], root: root)

        try moveToTrash([first])
        XCTAssertEqual(EmptyFolderCleanup.removeEmptyFolders(folders), [])
        XCTAssertTrue(exists(second))

        try moveToTrash([second])
        XCTAssertEqual(EmptyFolderCleanup.removeEmptyFolders(folders).count, 1)
    }

    func testStrictlyInsideNeverCountsTheFolderItselfOrTheDiskTop() {
        XCTAssertTrue(EmptyFolderCleanup.isStrictlyInside("/a/b/c", "/a/b"))
        XCTAssertFalse(EmptyFolderCleanup.isStrictlyInside("/a/b", "/a/b"))
        XCTAssertFalse(EmptyFolderCleanup.isStrictlyInside("/a/bc", "/a/b"))
        XCTAssertFalse(EmptyFolderCleanup.isStrictlyInside("/a", "/"))
    }
}

final class DeletedVideoCheckTests: XCTestCase {
    private var base: URL!
    private var root: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoongateDeletedVideos-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("Moongate", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        try? FileManager.default.removeItem(at: base)
    }

    /// A finished video with one version whose files are in `folder`.
    private func video(
        _ files: [(LibraryArtifactRole, String)],
        folder: URL? = nil,
        create: Bool = true
    ) throws -> MoongateCore.LibraryItem {
        let folder = folder ?? root!
        let artifacts = try files.map { role, path in try LibraryArtifact(role: role, relativePath: path) }
        if create {
            for (_, path) in files {
                let url = folder.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("x".utf8).write(to: url)
            }
        }
        return MoongateCore.LibraryItem(
            title: "Video",
            versions: [LibraryVersion(
                number: 1,
                processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1),
                artifacts: artifacts,
                rootPath: folder.path
            )]
        )
    }

    private func deleted(_ items: [MoongateCore.LibraryItem], busy: Set<UUID> = []) -> [UUID] {
        var roots: [UUID: URL] = [:]
        for item in items {
            for version in item.versions {
                for artifact in version.artifacts { roots[artifact.id] = version.root(default: root) }
            }
        }
        let candidates = DeletedVideoCheck.candidates(
            in: items,
            isBusy: { busy.contains($0) },
            url: { LibraryFileLocation.url(for: $0, root: roots[$0.id]!) },
            root: { roots[$0.id]! }
        )
        return DeletedVideoCheck.deletedItemIDs(candidates)
    }

    private func remove(_ relativePath: String, in folder: URL? = nil) throws {
        try FileManager.default.removeItem(at: (folder ?? root).appendingPathComponent(relativePath))
    }

    func testAVideoWhoseFilesAreAllGoneLeaves() throws {
        let item = try video([(.video, "Talk/talk.mp4"), (.sourceSubtitle, "Talk/talk.srt")])
        let kept = try video([(.video, "Other/other.mp4")])
        XCTAssertEqual(deleted([item, kept]), [], "Nothing deleted yet")

        try remove("Talk")
        XCTAssertEqual(deleted([item, kept]), [item.id])
    }

    func testDeletingOnlySomeFilesKeepsTheRecord() throws {
        let item = try video([(.video, "Talk/talk.mp4"), (.sourceSubtitle, "Talk/talk.srt")])
        try remove("Talk/talk.srt")
        XCTAssertEqual(deleted([item]), [], "The video is still there")
    }

    func testSubtitlesLeftBehindKeepTheRecord() throws {
        // A video moved or renamed by hand keeps its record; Locate File repairs it.
        let item = try video([
            (.video, "Talk/talk.mp4"), (.sourceSubtitle, "Talk/talk.srt"), (.subtitleDocument, "Talk/talk.subtitles.json"),
        ])
        try remove("Talk/talk.mp4")
        XCTAssertEqual(deleted([item]), [])
    }

    func testAMissingDownloadFolderChangesNothing() throws {
        let disk = base.appendingPathComponent("Volumes/Disk/Moongate", isDirectory: true)
        let item = try video([(.video, "Talk/talk.mp4")], folder: disk)
        // The disk is unplugged, or the folder renamed.
        try FileManager.default.moveItem(at: disk, to: base.appendingPathComponent("Renamed"))
        XCTAssertEqual(deleted([item]), [], "Every file looks gone, but the folder is not there to ask")
    }

    func testAFolderThatCannotBeReadChangesNothing() throws {
        let item = try video([(.video, "Talk/talk.mp4")])
        try remove("Talk")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
        guard !DeletedVideoCheck.isReadableFolder(root.path) else {
            throw XCTSkip("This account can read a folder without permissions")
        }
        XCTAssertEqual(deleted([item]), [])
    }

    func testAVideoATaskWorksOnNeverLeaves() throws {
        let item = try video([(.video, "Talk/talk.mp4")])
        try remove("Talk")
        XCTAssertEqual(deleted([item], busy: [item.id]), [])
    }

    func testADownloadThatNeverMadeAVideoNeverLeaves() throws {
        let failed = MoongateCore.LibraryItem(
            title: "Failed",
            versions: [LibraryVersion(number: 1, processing: ProcessingSummary(state: .failed, stage: .download, progress: 0))]
        )
        let subtitlesOnly = try video([(.sourceSubtitle, "Talk/talk.srt")], create: false)
        XCTAssertEqual(deleted([failed, subtitlesOnly]), [])
    }

    func testEveryVersionCounts() throws {
        let original = try LibraryArtifact(role: .video, relativePath: "Talk/v1.mp4")
        let again = try LibraryArtifact(role: .video, relativePath: "Talk/v2.mp4")
        for path in ["Talk/v1.mp4", "Talk/v2.mp4"] {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        let summary = ProcessingSummary(state: .completed, stage: .complete, progress: 1)
        let item = MoongateCore.LibraryItem(title: "Talk", versions: [
            LibraryVersion(number: 1, processing: summary, artifacts: [original], rootPath: root.path),
            LibraryVersion(number: 2, processing: summary, artifacts: [again], rootPath: root.path),
        ])
        try remove("Talk/v1.mp4")
        XCTAssertEqual(deleted([item]), [], "The second version still has its video")
        try remove("Talk/v2.mp4")
        XCTAssertEqual(deleted([item]), [item.id])
    }

    func testAPathThatLeavesItsFolderIsNeverJudged() throws {
        let item = try video([(.video, "Talk/talk.mp4")])
        try remove("Talk")
        let candidates = DeletedVideoCheck.candidates(
            in: [item], isBusy: { _ in false }, url: { _ in nil }, root: { _ in self.root }
        )
        XCTAssertEqual(candidates, [])
    }

    func testTheCandidateRemembersWhichFilesWereChecked() throws {
        let item = try video([(.video, "Talk/talk.mp4"), (.thumbnail, "Talk/talk.jpg")])
        let candidates = DeletedVideoCheck.candidates(
            in: [item], isBusy: { _ in false },
            url: { LibraryFileLocation.url(for: $0, root: self.root) }, root: { _ in self.root }
        )
        XCTAssertEqual(candidates.first?.recordedFiles, DeletedVideoCheck.recordedFiles(of: item))
        XCTAssertEqual(candidates.first?.recordedFiles.count, 2)
        XCTAssertEqual(candidates.first?.roots.count, 1)
    }

    func testARelinkedFileChangesWhatTheRecordPointsAt() throws {
        // Locate File keeps the artifact's id and changes its path: the
        // removal must see that the record no longer points at what was checked.
        let item = try video([(.video, "Talk/talk.mp4")])
        let original = try XCTUnwrap(item.versions.first?.artifacts.first)
        let relinked = try LibraryArtifact(id: original.id, role: .video, relativePath: "Moved/talk.mp4")
        var moved = item
        moved.versions[0].artifacts = [relinked]
        XCTAssertNotEqual(DeletedVideoCheck.recordedFiles(of: item), DeletedVideoCheck.recordedFiles(of: moved))
        var otherFolder = item
        otherFolder.versions[0].rootPath = base.appendingPathComponent("Other").path
        XCTAssertNotEqual(DeletedVideoCheck.recordedFiles(of: item), DeletedVideoCheck.recordedFiles(of: otherFolder))
    }

    func testAFolderMadeAfterTheRecordIsNotTheOneItsFilesWereIn() throws {
        // The download folder was renamed or moved away and a later download
        // (or a library brought to another Mac) made a new, empty one.
        let lastUpdated = Date().addingTimeInterval(-3 * 24 * 3600)
        let artifact = try LibraryArtifact(role: .video, relativePath: "Talk/talk.mp4")
        let item = MoongateCore.LibraryItem(
            title: "Talk",
            versions: [LibraryVersion(
                number: 1,
                processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1, updatedAt: lastUpdated),
                artifacts: [artifact],
                createdAt: lastUpdated,
                rootPath: root.path
            )],
            createdAt: lastUpdated,
            updatedAt: lastUpdated
        )
        XCTAssertEqual(deleted([item]), [], "The folder is newer than the record: its files may be elsewhere")

        // The same record in a folder that already existed back then does leave.
        let old = base.appendingPathComponent("Old", isDirectory: true)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.creationDate: lastUpdated.addingTimeInterval(-60)], ofItemAtPath: old.path)
        var inOld = item
        inOld.versions[0].rootPath = old.path
        XCTAssertEqual(deleted([inOld]), [inOld.id])
    }

    func testAReplacedFolderHasAnotherIdentity() throws {
        let before = try XCTUnwrap(DeletedVideoCheck.folderIdentity(root.path))
        XCTAssertEqual(DeletedVideoCheck.folderIdentity(root.path), before, "The same folder looks the same")
        try FileManager.default.moveItem(at: root, to: base.appendingPathComponent("Renamed"))
        XCTAssertNil(DeletedVideoCheck.folderIdentity(root.path))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertNotEqual(DeletedVideoCheck.folderIdentity(root.path), before, "A new folder under the old name is another folder")
    }

    func testOnlyFileWriteFlagsRefreshSearchWithoutWakingDeletionCheck() {
        let file = kFSEventStreamEventFlagItemIsFile
        let modified = kFSEventStreamEventFlagItemModified
        let created = kFSEventStreamEventFlagItemCreated
        let directory = kFSEventStreamEventFlagItemIsDir
        let flags = FSEventStreamEventFlags(file | modified)
        XCTAssertTrue(LibraryFolderWatcher.mayHaveWrittenFile(flags))
        XCTAssertFalse(LibraryFolderWatcher.mayHaveRemovedFiles(flags))
        XCTAssertTrue(LibraryFolderWatcher.mayHaveWrittenFile(FSEventStreamEventFlags(file | created)))
        XCTAssertFalse(LibraryFolderWatcher.mayHaveWrittenFile(FSEventStreamEventFlags(directory | modified)))
        XCTAssertFalse(LibraryFolderWatcher.mayHaveWrittenFile(FSEventStreamEventFlags(file | kFSEventStreamEventFlagItemRemoved)))
    }

    func testOnlyRemovalsWakeTheCheck() {
        func flags(_ value: Int) -> FSEventStreamEventFlags { FSEventStreamEventFlags(value) }
        XCTAssertTrue(LibraryFolderWatcher.mayHaveRemovedFiles(flags(kFSEventStreamEventFlagItemRemoved)))
        XCTAssertTrue(LibraryFolderWatcher.mayHaveRemovedFiles(flags(kFSEventStreamEventFlagItemRenamed)),
                      "Moving to the Trash is a rename")
        XCTAssertTrue(LibraryFolderWatcher.mayHaveRemovedFiles(flags(kFSEventStreamEventFlagRootChanged)))
        XCTAssertFalse(LibraryFolderWatcher.mayHaveRemovedFiles(
            flags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemModified)
        ), "A download writing its files does not")
    }
}
