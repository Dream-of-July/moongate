import CryptoKit
import Foundation
import MoongateRemoteCore
import Security

/// The files the phone may read, under ids that say nothing about them.
///
/// An id is a hash of a secret salt (the same across launches, see
/// `KeychainHostStore.fileIDSalt`), the library's id for the file, its size and
/// its modification time, so it changes when the file is replaced.
/// A path never comes from the phone: `file(id:)` only looks ids up, then
/// checks again that the file is still the one listed (a regular file of the
/// same size and date) and that, with every symlink resolved, it is still
/// inside the library folder it was listed under.
public final class FileIndex: @unchecked Sendable {
    public struct Entry: Sendable, Equatable {
        public var url: URL
        public var root: URL
        public var size: Int64
        public var modifiedAt: Date

        public init(url: URL, root: URL, size: Int64, modifiedAt: Date) {
            self.url = url
            self.root = root
            self.size = size
            self.modifiedAt = modifiedAt
        }
    }

    public enum Problem: Error, Equatable {
        /// Never listed, or listed before the last snapshot.
        case unknown
        /// Gone, replaced, or no longer a regular file.
        case changed
        /// Resolves to a place outside its library folder.
        case outside
    }

    private let salt: Data
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    public init(salt: Data = FileIndex.randomSalt()) {
        self.salt = salt
    }

    public static func randomSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }

    /// The id for one file as it is now.
    public func id(artifactID: UUID, size: Int64, modifiedAt: Date) -> String {
        var data = salt
        data.append(Data(artifactID.uuidString.utf8))
        data.append(Data("|\(size)|\(Self.milliseconds(modifiedAt))".utf8))
        return SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Replaces every entry: ids from an older snapshot stop working.
    public func replace(with newEntries: [String: Entry]) {
        lock.withLock { entries = newEntries }
    }

    public var count: Int { lock.withLock { entries.count } }

    /// The file behind an id, checked again now.
    public func file(id: String) -> Result<ServedFile, Problem> {
        guard let entry = lock.withLock({ entries[id] }) else { return .failure(.unknown) }
        return Self.validate(entry)
    }

    /// Whether `entry` still names the same regular file inside its root.
    public static func validate(_ entry: Entry) -> Result<ServedFile, Problem> {
        guard let resolved = realPath(entry.url.path), let root = realPath(entry.root.path) else {
            return .failure(.changed)
        }
        let rootPrefix = root.hasSuffix("/") ? root : root + "/"
        guard resolved.hasPrefix(rootPrefix) else { return .failure(.outside) }
        var info = stat()
        guard stat(resolved, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return .failure(.changed) }
        let size = Int64(info.st_size)
        let modified = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        guard size == entry.size, milliseconds(Date(timeIntervalSince1970: modified)) == milliseconds(entry.modifiedAt) else {
            return .failure(.changed)
        }
        return .success(ServedFile(url: URL(fileURLWithPath: resolved), size: size))
    }

    /// The file with every symlink resolved, when it is a regular file inside
    /// its root; nil otherwise. For files read whole on the Mac (subtitles),
    /// where size and date are not pinned.
    public static func containedPath(_ entry: Entry) -> URL? {
        guard let resolved = realPath(entry.url.path), let root = realPath(entry.root.path) else { return nil }
        let rootPrefix = root.hasSuffix("/") ? root : root + "/"
        var info = stat()
        guard resolved.hasPrefix(rootPrefix), stat(resolved, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return URL(fileURLWithPath: resolved)
    }

    /// The size and date of a regular file, symlinks followed; nil otherwise.
    public static func stamp(of url: URL) -> (size: Int64, modifiedAt: Date)? {
        var info = stat()
        guard stat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let modified = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        return (Int64(info.st_size), Date(timeIntervalSince1970: modified))
    }

    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// The canonical path with every symlink resolved, or nil when it does
    /// not exist.
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
