import CoreServices
import Darwin
import Foundation
import MoongateCore

// MARK: - Empty folders after Move to Trash

/// Move to Trash takes a video's files, and the folder they were in used to
/// stay behind, empty. These helpers find those folders before the files move
/// and afterwards remove the ones that hold nothing any more.
///
/// Only folders strictly inside the folder the files are relative to (a
/// download folder) are considered, with symlinks resolved, so that folder
/// itself and anything outside it are never touched. A folder that still holds
/// any file other than what Finder writes by itself stays. Removing never
/// deletes content: Finder leftovers are unlinked one by one and the folder
/// goes with `rmdir`, which fails when anything else appeared meanwhile.
enum EmptyFolderCleanup {
    /// A folder that may go once it is empty, and the folder it must stay
    /// inside. Both are real paths (symlinks resolved).
    struct Folder: Hashable, Sendable {
        let path: String
        let rootPath: String
    }

    /// What Finder writes into a folder on its own. A folder holding only
    /// these counts as empty.
    static let finderLeftovers: Set<String> = [".DS_Store", "Icon\r", "._.DS_Store"]

    /// The folders `files` are in, and the ones above them up to (not
    /// including) `root`. Call it before the files move: a folder is only
    /// listed while it exists, and its real path is taken now.
    static func candidates(for files: [URL], root: URL) -> [Folder] {
        guard let rootPath = realPath(root.standardizedFileURL.path) else { return [] }
        var seen = Set<String>()
        var result: [Folder] = []
        for file in files {
            var folder = file.standardizedFileURL.deletingLastPathComponent()
            while let path = realPath(folder.path), isStrictlyInside(path, rootPath) {
                if seen.insert(path).inserted {
                    result.append(Folder(path: path, rootPath: rootPath))
                }
                folder = folder.deletingLastPathComponent()
            }
        }
        return result
    }

    /// Removes each folder that now holds nothing but Finder leftovers,
    /// deepest first, so a parent left empty by its child goes too. Returns
    /// the folders removed.
    @discardableResult
    static func removeEmptyFolders(_ folders: [Folder]) -> [String] {
        let ordered = Set(folders).sorted { lhs, rhs in
            let left = depth(lhs.path), right = depth(rhs.path)
            return left != right ? left > right : lhs.path < rhs.path
        }
        var removed: [String] = []
        for folder in ordered where removeIfEmpty(folder) {
            removed.append(folder.path)
        }
        return removed
    }

    private static func removeIfEmpty(_ folder: Folder) -> Bool {
        // Checked again: a link may point elsewhere by now.
        guard let path = realPath(folder.path), path == folder.path,
              let rootPath = realPath(folder.rootPath), rootPath == folder.rootPath,
              isStrictlyInside(path, rootPath),
              let names = try? FileManager.default.contentsOfDirectory(atPath: path),
              names.allSatisfy(finderLeftovers.contains) else {
            return false
        }
        let leftovers = names.map { path + "/" + $0 }
        // Only plain files are leftovers; anything else keeps the folder.
        guard leftovers.allSatisfy(isRegularFile) else { return false }
        for leftover in leftovers { unlink(leftover) }
        return rmdir(path) == 0
    }

    /// Inside `root` and not `root` itself. `/` never counts as a root.
    static func isStrictlyInside(_ path: String, _ root: String) -> Bool {
        guard root != "/" else { return false }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(prefix) && path.count > prefix.count
    }

    /// The path with every symlink resolved, or nil when it does not exist.
    static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    private static func depth(_ path: String) -> Int {
        path.split(separator: "/").count
    }
}

// MARK: - Videos deleted outside the app

/// Which library records lost their files because someone deleted them, for
/// example in Finder. Such a record leaves the library on its own.
///
/// The rule: a record goes when it once had a video (an original, a converted
/// or a burned video in any version) and none of the files of any of its
/// versions is there any more. Only existence is checked, nothing is read.
/// A record whose subtitles or other files are still there stays: a video
/// that was moved or renamed by hand keeps its record, and Locate File can
/// repair it, while deleting the video's folder or all of its files removes
/// it.
///
/// It never acts on
/// - a record that never had a video (a failed or never finished download),
/// - a record a task or an export still works on, or one a quit interrupted
///   (`isBusy`),
/// - a record with a file path that leaves its folder,
/// - a record whose folder (the download folder its paths are relative to)
///   is missing or cannot be read: an unplugged disk, a renamed folder or a
///   folder the app may not read would make every file look gone.
enum DeletedVideoCheck {
    struct Candidate: Sendable, Equatable {
        let itemID: UUID
        /// Every artifact of every version, so the removal can confirm nothing
        /// was added in the meantime.
        let artifactIDs: Set<UUID>
        let files: [URL]
        /// The folders the files are relative to.
        let roots: [URL]
    }

    /// The roles that make a record a downloaded video.
    static let videoRoles: Set<LibraryArtifactRole> = [.video, .renderedVideo, .export]

    /// The records worth checking, with what to check. Reads no disk.
    static func candidates(
        in items: [LibraryItem],
        isBusy: (UUID) -> Bool,
        url: (LibraryArtifact) -> URL?,
        root: (LibraryArtifact) -> URL
    ) -> [Candidate] {
        items.compactMap { item in
            let artifacts = item.versions.flatMap(\.artifacts)
            guard artifacts.contains(where: { videoRoles.contains($0.role) }), !isBusy(item.id) else { return nil }
            var files: [URL] = []
            var roots: [URL] = []
            var seenRoots = Set<String>()
            for artifact in artifacts {
                guard let file = url(artifact) else { return nil }
                files.append(file)
                let folder = root(artifact)
                if seenRoots.insert(folder.standardizedFileURL.path).inserted { roots.append(folder) }
            }
            return Candidate(itemID: item.id, artifactIDs: Set(artifacts.map(\.id)), files: files, roots: roots)
        }
    }

    /// The candidates whose files are all gone from folders that can be read.
    static func deletedItemIDs(_ candidates: [Candidate]) -> [UUID] {
        var readable: [String: Bool] = [:]
        func canRead(_ folder: URL) -> Bool {
            let path = folder.standardizedFileURL.path
            if let known = readable[path] { return known }
            let answer = isReadableFolder(path)
            readable[path] = answer
            return answer
        }
        return candidates.filter { candidate in
            candidate.roots.allSatisfy(canRead) && candidate.files.allSatisfy { isGone($0.path) }
        }
        .map(\.itemID)
    }

    /// The folder exists, is a folder, and can be listed.
    static func isReadableFolder(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return false }
        guard let directory = opendir(path) else { return false }
        closedir(directory)
        return true
    }

    /// Only "no such file" counts as gone; any other error means the file
    /// may still be there.
    static func isGone(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) != 0 else { return false }
        return errno == ENOENT || errno == ENOTDIR
    }
}

// MARK: - Watching the download folders

/// Calls back when something inside the watched folders is removed or
/// renamed, such as a video moved to the Trash in Finder. FSEvents watches
/// the whole tree; its latency groups a burst of changes, and the caller
/// waits a little longer before it looks.
@MainActor
final class LibraryFolderWatcher {
    private final class Callback {
        let handler: @MainActor () -> Void
        init(_ handler: @escaping @MainActor () -> Void) { self.handler = handler }
    }

    private(set) var paths: [String] = []
    private let callback: Callback
    nonisolated(unsafe) private var stream: FSEventStreamRef?

    init(onChange: @escaping @MainActor () -> Void) {
        callback = Callback(onChange)
    }

    deinit {
        if let stream { Self.close(stream) }
    }

    /// Watches these folders, or nothing for an empty list. The same folders
    /// again change nothing.
    func watch(_ folders: [String]) {
        let folders = Array(Set(folders)).sorted()
        guard folders != paths else { return }
        if let stream { Self.close(stream) }
        stream = nil
        paths = folders
        guard !folders.isEmpty else { return }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault, Self.receive, &context, folders as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags
        ) else {
            paths = []
            return
        }
        FSEventStreamSetDispatchQueue(created, DispatchQueue.main)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            paths = []
            return
        }
        stream = created
    }

    func stop() { watch([]) }

    /// Whether an event may mean a file is gone. New and changed files, such
    /// as a download in progress, do not.
    nonisolated static func mayHaveRemovedFiles(_ flags: FSEventStreamEventFlags) -> Bool {
        let removal = kFSEventStreamEventFlagItemRemoved
            | kFSEventStreamEventFlagItemRenamed
            | kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagRootChanged
            | kFSEventStreamEventFlagUnmount
            | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped
        return flags & FSEventStreamEventFlags(removal) != 0
    }

    private static let receive: FSEventStreamCallback = { _, info, count, _, flags, _ in
        guard let info else { return }
        let events = UnsafeBufferPointer(start: flags, count: count)
        guard events.contains(where: LibraryFolderWatcher.mayHaveRemovedFiles) else { return }
        let callback = Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue()
        // The stream delivers on the main queue.
        MainActor.assumeIsolated { callback.handler() }
    }

    nonisolated private static func close(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
