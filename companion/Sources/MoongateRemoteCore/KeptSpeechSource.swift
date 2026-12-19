#if canImport(Darwin)
import Darwin
import Foundation

/// A selection made by the explicit phone transcript action, not a media URL
/// received from the network. The caller owns the current saved record.
/// Custody binds the selected kept bytes, not the recording’s provenance.
public struct KeptSpeechSource: Sendable {
    public enum Failure: Error, Equatable { case changed, unsupportedVolume, snapshotUnavailable }

    private let path: URL
    private let parentIdentity: Identity
    private let sourceStamp: Stamp
    private let name: String

    public init(url: URL, directoryName: String, fileName: String, declaredSize: Int64) throws {
        let folder = url.deletingLastPathComponent()
        guard Self.isLocalURL(url), Self.isLeaf(directoryName), Self.isLeaf(fileName),
              folder.lastPathComponent == directoryName, url.lastPathComponent == fileName,
              let parent = FD.openDirectory(folder), let identity = parent.ownedDirectory,
              let (_, stamp) = parent.regularFile(fileName), stamp.size == declaredSize else {
            throw Failure.changed
        }
        path = url
        parentIdentity = identity
        sourceStamp = stamp
        name = fileName
    }

    /// Do not use a cached URL resource value as proof that the selection is
    /// still backed by the same file. Check the name via the held parent.
    public func matches(_ url: URL) -> Bool {
        url == path && selected() != nil
    }

    /// Decode only a private, copy-on-write clone of the already admitted
    /// input descriptor. The URL is valid only while the closure is running.
    /// Never copy arbitrary remote URLs or fall back to another media file.
    public func withSnapshot<T: Sendable>(
        in temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        _ read: @Sendable (URL) async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        guard let (sourceParent, source) = selected() else { throw Failure.changed }
        guard Self.isLocalURL(temporaryDirectory), let root = FD.openDirectory(temporaryDirectory),
              let rootID = root.ownedDirectory else {
            throw Failure.snapshotUnavailable
        }

        guard rootID.dev == parentIdentity.dev else { throw Failure.unsupportedVolume }

        let folderName = "speech-\(UUID().uuidString)"
        guard folderName.withCString({ mkdirat(root.raw, $0, 0o700) }) == 0 else {
            throw Failure.snapshotUnavailable
        }
        guard let folder = root.child(folderName, flags: Self.directoryFlags), let snapshotDir = folder.ownedDirectory,
              root.directoryNamed(folderName) == snapshotDir else { throw Failure.snapshotUnavailable }

        func stillOwnsDirectory() -> Bool {
            root.ownedDirectory == rootID && FD.openDirectory(temporaryDirectory)?.ownedDirectory == rootID
                && folder.ownedDirectory == snapshotDir && root.directoryNamed(folderName) == snapshotDir
        }
        defer {
            // Remove only our still-named empty directory. If its identity
            // or contents changed, leave it rather than cleaning recursively.
            if stillOwnsDirectory() { folderName.withCString { _ = unlinkat(root.raw, $0, AT_REMOVEDIR) } }
        }
        let ext = path.pathExtension
        let ascii = ext.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
        let leaf = !ext.isEmpty && ext.utf8.count <= 12 && ascii ? "audio.\(ext)" : "audio"
        guard source.stamp == sourceStamp, sourceParent.stampNamed(name) == sourceStamp else {
            throw Failure.changed
        }
        guard stillOwnsDirectory() else { throw Failure.snapshotUnavailable }
        let cloneError = leaf.withCString { name -> Int32? in
            let result = fclonefileat(source.raw, folder.raw, name, 0)
            return result == 0 ? nil : errno
        }
        if let cloneError { throw Self.cloneFailure(cloneError) }
        guard let (snapshot, captured) = folder.regularFile(leaf),
              captured.size == sourceStamp.size, captured.identity != sourceStamp.identity else {
            throw Failure.snapshotUnavailable
        }
        func stillOwnsSnapshot() -> Bool {
            stillOwnsDirectory() && snapshot.stamp == captured && folder.stampNamed(leaf) == captured
        }
        defer {
            // Check the held file against its current no-follow name. An
            // unrelated replacement is not ours to remove, even on failure.
            if stillOwnsSnapshot() { leaf.withCString { _ = unlinkat(folder.raw, $0, 0) } }
        }

        try Task.checkCancellation()
        guard source.stamp == sourceStamp, selected() != nil else { throw Failure.changed }
        guard stillOwnsSnapshot() else { throw Failure.snapshotUnavailable }
        let snapshotURL = temporaryDirectory.appendingPathComponent(folderName, isDirectory: true).appendingPathComponent(leaf)
        let value = try await read(snapshotURL)
        try Task.checkCancellation()
        guard source.stamp == sourceStamp, selected() != nil else { throw Failure.changed }
        guard stillOwnsSnapshot() else { throw Failure.snapshotUnavailable }
        return value
    }

    // Only a real capability failure permits the caller to consider its
    // existing unproven transcription path. Permission or identity failures
    // must not be turned into weaker decode attempts.
    static func cloneFailure(_ code: Int32) -> Failure {
        switch code {
        case EXDEV, ENOTSUP, EOPNOTSUPP, ENOSYS: .unsupportedVolume
        default: .snapshotUnavailable
        }
    }

    private func selected() -> (FD, FD)? {
        guard let folder = FD.openDirectory(path.deletingLastPathComponent()), folder.ownedDirectory == parentIdentity,
              let (file, current) = folder.regularFile(name), current == sourceStamp else { return nil }
        return (folder, file)
    }

    private static func isLocalURL(_ url: URL) -> Bool {
        url.isFileURL && (url.host ?? "").isEmpty && url.path.hasPrefix("/") && !url.path.utf8.contains(0)
    }
    private static func isLeaf(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255
            && !name.contains("/") && !name.contains("\\") && !name.utf8.contains(0)
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static let fileFlags = O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC

    private struct Identity: Equatable, Sendable {
        let dev: dev_t
        let ino: ino_t
        init(_ info: stat) { dev = info.st_dev; ino = info.st_ino }
    }

    private struct Stamp: Equatable, Sendable {
        let identity: Identity
        let size: Int64
        let times: [Int]
        init?(_ info: stat) {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_mode & 0o022 == 0, info.st_nlink == 1, info.st_size > 0,
                  info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
            identity = Identity(info)
            size = info.st_size
            times = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec, info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
        }
    }

    private final class FD {
        let handle: FileHandle
        var raw: Int32 { handle.fileDescriptor }
        init?(_ raw: Int32) {
            guard raw >= 0 else { return nil }
            handle = FileHandle(fileDescriptor: raw, closeOnDealloc: true)
        }

        static func openDirectory(_ url: URL) -> FD? {
            FD(url.path.withCString { Darwin.open($0, KeptSpeechSource.directoryFlags) })
        }
        func child(_ name: String, flags: Int32) -> FD? {
            FD(name.withCString { openat(raw, $0, flags) })
        }
        private var info: stat? {
            var value = stat()
            return fstat(raw, &value) == 0 ? value : nil
        }
        private var isLocal: Bool {
            var volume = statfs()
            return fstatfs(raw, &volume) == 0 && volume.f_flags & UInt32(MNT_LOCAL) != 0
        }
        private func lstatChild(_ name: String) -> stat? {
            var info = stat()
            return name.withCString { fstatat(raw, $0, &info, AT_SYMLINK_NOFOLLOW) } == 0 ? info : nil
        }
        private static func directory(_ info: stat?) -> Identity? {
            guard let info, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
                  info.st_mode & 0o022 == 0, info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
            return Identity(info)
        }
        var ownedDirectory: Identity? { isLocal ? Self.directory(info) : nil }
        func directoryNamed(_ name: String) -> Identity? { Self.directory(lstatChild(name)) }
        var stamp: Stamp? { info.flatMap(Stamp.init) }
        func stampNamed(_ name: String) -> Stamp? { lstatChild(name).flatMap(Stamp.init) }
        func regularFile(_ name: String) -> (FD, Stamp)? {
            guard let before = stampNamed(name), let fd = child(name, flags: KeptSpeechSource.fileFlags),
                  fd.isLocal, fd.stamp == before, stampNamed(name) == before else { return nil }
            return (fd, before)
        }
    }
}
#endif
