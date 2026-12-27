import Foundation
import MoongateCore
@testable import Moongate
import XCTest

final class PhoneLibraryTrashTests: XCTestCase {
    private let fm = FileManager.default
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("library") }
    private var trash: URL { base.appendingPathComponent("test-trash") }
    private var moved = [String]()

    override func setUpWithError() throws {
        for dir in [root, trash] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws { try fm.removeItem(at: base) }

    @discardableResult
    private func file(_ name: String, in directory: URL? = nil) throws -> URL {
        let url = (directory ?? root).appendingPathComponent(name)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([7]).write(to: url)
        return url
    }

    private func item(_ names: [String], folder: URL? = nil, busy: Bool = false) throws -> MoongateCore.LibraryItem {
        let artifacts = try names.map { try LibraryArtifact(role: .video, relativePath: $0) }
        return MoongateCore.LibraryItem(title: "test", versions: [.init(number: 1,
            processing: .init(state: busy ? .transcribing : .completed, stage: busy ? .transcribe : .complete, progress: busy ? 0 : 1),
            artifacts: artifacts, rootPath: folder?.path)])
    }

    private func move(_ item: MoongateCore.LibraryItem, in library: inout LibraryEnvelope, failing: String? = nil) throws {
        try PhoneLibraryTrash.move(item.id, in: &library, expected: item, defaultRoot: root, chosenRoot: root, check: {}) { url in
            if url.lastPathComponent == failing { throw CocoaError(.fileWriteNoPermission) }
            try fm.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString))
            moved.append(url.lastPathComponent)
        }
    }

    func testOnlyOwnedFilesAndEmptyManagedDirectoriesEnterTrash() throws {
        let paths = ["show/own/one.mp4", "show/own/two.mp4", "other/three.mp4"]
        for path in paths { try file(path) }
        let unrelated = try file("other/notes.txt")
        let target = try item(paths)
        let neighbor = try item(["show/missing.mp4"])
        var records = LibraryEnvelope(items: [target, neighbor])
        try move(target, in: &records)
        XCTAssertEqual(records.items, [neighbor])
        XCTAssertEqual(Set(moved), ["one.mp4", "two.mp4", "three.mp4", "own"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: trash.path).count, 4)
        XCTAssertTrue(fm.fileExists(atPath: root.appendingPathComponent("show").path))
        XCTAssertTrue(fm.fileExists(atPath: unrelated.path))
    }

    func testSharedFileAndAliasAndTheirFolderStay() throws {
        let shared = try file("group/shared.mp4")
        let link = root.appendingPathComponent("group/alias.mp4")
        try fm.linkItem(at: shared, to: link)
        try file("group/mine.mp4")
        let target = try item(["group/shared.mp4", "group/alias.mp4", "group/mine.mp4"])
        let neighbor = try item(["group/shared.mp4"])
        var records = LibraryEnvelope(items: [target, neighbor])
        try move(target, in: &records)
        XCTAssertEqual(moved, ["mine.mp4"])
        XCTAssertEqual(records.items, [neighbor])
        XCTAssertTrue(fm.fileExists(atPath: shared.path))
        XCTAssertTrue(fm.fileExists(atPath: link.path))
    }

    func testUnmanagedRootAndSymlinksNeverMoveAnything() throws {
        let outside = base.appendingPathComponent("external")
        let external = try file("video.mp4", in: outside)
        try fm.createSymbolicLink(at: root.appendingPathComponent("folder"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: root.appendingPathComponent("file.mp4"), withDestinationURL: external)
        try file("ok.mp4")
        for target in [try item(["video.mp4"], folder: outside), try item(["ok.mp4", "folder/video.mp4"]), try item(["file.mp4"])] {
            var records = LibraryEnvelope(items: [target])
            XCTAssertThrowsError(try move(target, in: &records)) { XCTAssertEqual($0 as? PhoneLibraryTrash.Problem, .unsafe) }
            XCTAssertEqual(records.items, [target])
            XCTAssertEqual(moved, [])
            XCTAssertEqual(try Data(contentsOf: external), Data([7]))
        }
    }

    func testBusyMissingAndChangedRecordAreRejected() throws {
        let target = try item(["a.mp4"], busy: true)
        try file("a.mp4")
        var records = LibraryEnvelope(items: [target])
        XCTAssertThrowsError(try move(target, in: &records)) { XCTAssertEqual($0 as? PhoneLibraryTrash.Problem, .busy) }
        let missing = try item(["a.mp4"])
        XCTAssertThrowsError(try move(missing, in: &records)) { XCTAssertEqual($0 as? PhoneLibraryTrash.Problem, .missing) }
        records.items = [missing]
        records.items[0].versions[0].artifacts = []
        XCTAssertThrowsError(try move(missing, in: &records)) { XCTAssertEqual($0 as? PhoneLibraryTrash.Problem, .unsafe) }
        XCTAssertTrue(moved.isEmpty)
    }

    func testUnrelatedReplacementAtTheSamePathStays() throws {
        let url = try file("a.mp4")
        for (size, date) in [(Int64(99), Date()), (Int64(1), Date.distantPast)] {
            var target = try item(["a.mp4"])
            target.versions[0].artifacts = [try LibraryArtifact(role: .video, relativePath: "a.mp4", size: size, modifiedAt: date)]
            var records = LibraryEnvelope(items: [target])
            XCTAssertThrowsError(try move(target, in: &records)) { XCTAssertEqual($0 as? PhoneLibraryTrash.Problem, .unsafe) }
            XCTAssertEqual(try Data(contentsOf: url), Data([7]))
        }
    }

    func testEditedSubtitlesAndFinderLeftoversDoNotBlockRemoval() throws {
        try file("show/a.mp4")
        try file("show/.DS_Store")
        var target = try item(["show/a.mp4"])
        for (name, role) in [("a.srt", LibraryArtifactRole.sourceSubtitle), ("a.zh.srt", .translatedSubtitle),
                             ("a.subtitles.json", .subtitleDocument), ("a.screen.json", .screenText)] {
            try file("show/" + name)
            target.versions[0].artifacts.append(
                try LibraryArtifact(role: role, relativePath: "show/" + name, size: 99, modifiedAt: .distantPast))
        }
        var records = LibraryEnvelope(items: [target])
        try move(target, in: &records)
        XCTAssertTrue(records.items.isEmpty)
        XCTAssertEqual(Set(moved), ["a.mp4", "a.srt", "a.zh.srt", "a.subtitles.json", "a.screen.json", "show"])
    }

    func testFailedFileOrFolderLeavesRecordAndReportsPartial() throws {
        for failure in ["b.mp4", "owned"] {
            let target = try item(["owned/a.mp4", "owned/b.mp4"])
            try file("owned/a.mp4")
            try file("owned/b.mp4")
            var records = LibraryEnvelope(items: [target])
            moved = []
            XCTAssertThrowsError(try move(target, in: &records, failing: failure)) {
                XCTAssertEqual($0 as? PhoneLibraryTrash.Problem, .partial)
            }
            XCTAssertEqual(records.items, [target])
            XCTAssertEqual(moved, failure == "owned" ? ["a.mp4", "b.mp4"] : ["a.mp4"])
        }
    }
}
