import Foundation
import MoongateRemoteCore
@testable import MoongateRemoteHost
import XCTest

/// File ids say nothing about the file, stop working when it changes, and
/// never lead outside the library folder.
final class FileIndexTests: XCTestCase {
    private var folder: URL!
    private var root: URL!

    override func setUpWithError() throws {
        folder = try makeTemporaryFolder()
        root = folder.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func write(_ name: String, in directory: URL, bytes: Int = 64) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    private func entry(for url: URL) throws -> FileIndex.Entry {
        let stamp = try XCTUnwrap(FileIndex.stamp(of: url))
        return FileIndex.Entry(url: url, root: root, size: stamp.size, modifiedAt: stamp.modifiedAt)
    }

    func testIdsAreOpaqueAndChangeWithTheFile() {
        let index = FileIndex(salt: Data(repeating: 1, count: 32))
        let artifact = UUID()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let id = index.id(artifactID: artifact, size: 100, modifiedAt: date)

        XCTAssertEqual(id.count, 32)
        XCTAssertTrue(id.allSatisfy(\.isHexDigit))
        XCTAssertFalse(id.localizedCaseInsensitiveContains(artifact.uuidString.prefix(8)))
        XCTAssertEqual(index.id(artifactID: artifact, size: 100, modifiedAt: date), id, "Stable while the file is")
        XCTAssertNotEqual(index.id(artifactID: artifact, size: 101, modifiedAt: date), id)
        XCTAssertNotEqual(index.id(artifactID: artifact, size: 100, modifiedAt: date.addingTimeInterval(1)), id)
        XCTAssertNotEqual(FileIndex(salt: Data(repeating: 2, count: 32)).id(artifactID: artifact, size: 100, modifiedAt: date), id,
                          "Another Mac's salt makes other ids")
    }

    func testAListedFileIsServedResolved() throws {
        let url = try write("video.mp4", in: root)
        let index = FileIndex(salt: Data(repeating: 1, count: 32))
        let listed = try entry(for: url)
        index.replace(with: ["abc": listed])

        let served = try index.file(id: "abc").get()
        XCTAssertEqual(served.size, 64)
        XCTAssertEqual(served.url.resolvingSymlinksInPath().path, url.resolvingSymlinksInPath().path)
        XCTAssertEqual(index.file(id: "other"), .failure(.unknown))

        index.replace(with: [:])
        XCTAssertEqual(index.file(id: "abc"), .failure(.unknown), "Ids from an older listing stop working")
    }

    func testAFileReplacedSinceItWasListedIsRefused() throws {
        let url = try write("video.mp4", in: root)
        let listed = try entry(for: url)

        try Data(repeating: 8, count: 65).write(to: url)
        XCTAssertEqual(FileIndex.validate(listed), .failure(.changed), "Other size")

        try Data(repeating: 7, count: 64).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: listed.modifiedAt.addingTimeInterval(-60)], ofItemAtPath: url.path)
        XCTAssertEqual(FileIndex.validate(listed), .failure(.changed), "Same size, other date")

        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(FileIndex.validate(listed), .failure(.changed), "Gone")
    }

    func testASymlinkOutOfTheLibraryIsRefused() throws {
        let outside = folder.appendingPathComponent("private", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let secret = try write("secret.mp4", in: outside)
        let link = root.appendingPathComponent("video.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secret)

        let stamp = try XCTUnwrap(FileIndex.stamp(of: link), "The link resolves to a regular file")
        let listed = FileIndex.Entry(url: link, root: root, size: stamp.size, modifiedAt: stamp.modifiedAt)
        XCTAssertEqual(FileIndex.validate(listed), .failure(.outside))
        XCTAssertNil(FileIndex.containedPath(listed))

        // A path that climbs out with ".." is refused the same way.
        let climbing = FileIndex.Entry(
            url: root.appendingPathComponent("../private/secret.mp4"), root: root,
            size: stamp.size, modifiedAt: stamp.modifiedAt
        )
        XCTAssertEqual(FileIndex.validate(climbing), .failure(.outside))
    }

    func testASymlinkInsideTheLibraryIsServed() throws {
        let target = try write("real.mp4", in: root)
        let link = root.appendingPathComponent("alias.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let listed = try entry(for: link)
        XCTAssertEqual(try FileIndex.validate(listed).get().size, 64)
    }

    func testAFolderIsNotAFile() throws {
        let directory = root.appendingPathComponent("folder.mp4", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertNil(FileIndex.stamp(of: directory))
        let listed = FileIndex.Entry(url: directory, root: root, size: 0, modifiedAt: Date())
        XCTAssertEqual(FileIndex.validate(listed), .failure(.changed))
        XCTAssertNil(FileIndex.containedPath(listed))
    }
}
