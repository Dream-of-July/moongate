import Darwin
import Foundation
import MoongateCore

/// The phone can name one record only. Resolve ownership against *all* versions
/// in the same store mutation that removes the record.
enum PhoneLibraryTrash {
    enum Problem: Error { case missing, busy, unsafe, partial }

    // Foundation presents the system temporary directories as /var and
    // /tmp, while Darwin.realpath includes their /private prefix. Never
    // canonicalize an arbitrary library subdirectory into an allowed one.
    private static func physical(_ path: String) -> String {
        path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
    }

    private static let rewrittenInPlace: Set<LibraryArtifactRole> = [
        .sourceSubtitle, .translatedSubtitle, .subtitleDocument, .screenText
    ]

    private struct Identity: Hashable {
        let device: dev_t
        let inode: ino_t

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }
    }

    static func move(
        _ id: UUID, in library: inout LibraryEnvelope, expected: LibraryItem,
        defaultRoot: URL, chosenRoot: URL, check: () throws -> Void, trash: (URL) throws -> Void
    ) throws {
        guard let index = library.items.firstIndex(where: { $0.id == id }) else { throw Problem.missing }
        let item = library.items[index]
        guard item.latestVersion?.processing.state.isActive != true else { throw Problem.busy }
        guard item.id == expected.id, item.createdAt == expected.createdAt,
              DeletedVideoCheck.recordedFiles(of: item) == DeletedVideoCheck.recordedFiles(of: expected),
              !library.items.dropFirst(index + 1).contains(where: { $0.id == id }) else { throw Problem.unsafe }

        var protected = Set<Identity>()
        var sharedFolders = Set<String>()
        for other in library.items where other.id != id {
            for version in other.versions {
                let root = version.root(default: defaultRoot).standardizedFileURL
                sharedFolders.insert(physical(root.path).lowercased())
                for artifact in version.artifacts {
                    guard let file = LibraryFileLocation.url(for: artifact, root: root) else { throw Problem.unsafe }
                    if let identity = Identity(file) { protected.insert(identity) }
                    // Even a missing file reserves its folder for its owner.
                    var parent = file.deletingLastPathComponent()
                    while EmptyFolderCleanup.isStrictlyInside(parent.path, root.path) {
                        sharedFolders.insert(physical(parent.path).lowercased())
                        sharedFolders.insert(physical(parent.resolvingSymlinksInPath().path).lowercased())
                        parent = parent.deletingLastPathComponent()
                    }
                }
            }
        }

        let allowed = Set([defaultRoot, chosenRoot].map { physical($0.standardizedFileURL.path) })
        var files: [URL: Identity] = [:]
        var folders = Set<EmptyFolderCleanup.Folder>()
        for version in item.versions where !version.artifacts.isEmpty {
            let root = version.root(default: defaultRoot).standardizedFileURL
            guard allowed.contains(physical(root.path)), root.path != "/",
                  EmptyFolderCleanup.realPath(root.path) == physical(root.path) else { throw Problem.unsafe }
            for artifact in version.artifacts {
                guard let file = LibraryFileLocation.url(for: artifact, root: root),
                      EmptyFolderCleanup.isStrictlyInside(file.path, root.path) else { throw Problem.unsafe }
                var info = stat()
                if lstat(file.path, &info) != 0 {
                    guard errno == ENOENT else { throw Problem.unsafe }
                    continue
                }
                guard info.st_mode & S_IFMT == S_IFREG, EmptyFolderCleanup.realPath(file.path) == physical(file.path),
                      let identity = Identity(file) else { throw Problem.unsafe }
                guard !protected.contains(identity) else { continue }
                files[file] = identity
                folders.formUnion(EmptyFolderCleanup.candidates(for: [file], root: root))
                // Editing or retiming rewrites these in place and leaves the
                // recorded size and date as they were.
                guard !rewrittenInPlace.contains(artifact.role) else { continue }
                // A file replaced at the recorded path no longer belongs to
                // this record. Library timestamps are compared at ms precision.
                let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
                if let size = artifact.size, size != info.st_size { throw Problem.unsafe }
                if let date = artifact.modifiedAt, abs(date.timeIntervalSince1970 - modified) >= 0.001 {
                    throw Problem.unsafe
                }
            }
        }

        try check()
        let target = LibraryWorkspaceModel.TrashPlan.Target(id: id, urls: files.keys.sorted { $0.path < $1.path })
        let outcome = LibraryWorkspaceModel.trashFiles(of: [target]) { url in
            try check()
            guard EmptyFolderCleanup.realPath(url.path) == physical(url.path), Identity(url) == files[url] else { throw Problem.unsafe }
            try trash(url)
        }
        guard outcome.failed.isEmpty else { throw Problem.partial }

        // The desktop cleanup uses rmdir. Here the directory itself must go
        // through the injected Trash operation, and only if nothing
        // but Finder's own files is left in it.
        for folder in folders.sorted(by: { $0.path.count > $1.path.count }) {
            guard !sharedFolders.contains(folder.path.lowercased()), !allowed.contains(folder.path) else { continue }
            guard EmptyFolderCleanup.realPath(folder.path) == folder.path,
                  EmptyFolderCleanup.realPath(folder.rootPath) == folder.rootPath,
                  EmptyFolderCleanup.isStrictlyInside(folder.path, folder.rootPath),
                  let contents = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { throw Problem.partial }
            guard contents.allSatisfy(EmptyFolderCleanup.finderLeftovers.contains) else { continue }
            try check()
            do { try trash(URL(fileURLWithPath: folder.path, isDirectory: true)) }
            catch { throw Problem.partial }
        }
        try check()
        library.items.remove(at: index)
    }
}
