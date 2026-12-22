import Darwin
import Foundation
import MoongateCore
import MoongateRemoteHost

/// Covers the gap between renaming the verified file and saving its record.
/// The journal lives with the Mac library, never in a phone-supplied location.
struct PendingPhoneUpload: Codable {
    let id: UUID
    let root: URL
    let ext: String
    private let device: dev_t
    private let inode: ino_t
    private let size: Int64
    private let modified: Date

    private var folder: URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    var destination: URL { folder.appendingPathComponent("video").appendingPathExtension(ext) }

    private static func directory(_ store: LibraryStore) -> URL {
        store.fileURL.deletingLastPathComponent().appendingPathComponent("RemotePending", isDirectory: true)
    }

    private func journal(_ store: LibraryStore) -> URL { Self.directory(store).appendingPathComponent(id.uuidString) }

    init(file: URL, id: UUID, root: URL, ext: String, byteCount: Int64) throws {
        var info = stat()
        guard PipelineRunner.videoExtensions.contains(ext),
              lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == byteCount,
              let stamp = FileIndex.stamp(of: file) else { throw HostVideoUpload.invalidVideo }
        self.id = id
        self.root = root
        self.ext = ext
        device = info.st_dev
        inode = info.st_ino
        size = byteCount
        modified = stamp.modifiedAt
    }

    func promote(_ file: URL, store: LibraryStore) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.directory(store), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: journal(store), options: .atomic)
        guard mkdir(folder.path, 0o700) == 0 else {
            finish(store)
            throw HostTransferFailure(.hostError, "Mac 无法创建视频目录")
        }
        guard renamex_np(file.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            rmdir(folder.path)
            finish(store)
            throw HostTransferFailure(.hostError, "Mac 无法保存视频")
        }
    }

    func finish(_ store: LibraryStore) { unlink(journal(store).path) }

    /// Never unlink a listed file, a replacement, a symlink, or a directory
    /// with other contents. Leave an inaccessible volume for the next start.
    func recover(_ store: LibraryStore, items: [MoongateCore.LibraryItem]) {
        guard PipelineRunner.videoExtensions.contains(ext), root.path != "/",
              EmptyFolderCleanup.realPath(root.path) == root.path else { return }
        // A recovery scan or restored library may already list the same
        // video under a different item id.
        for item in items {
            if item.id == id { finish(store); return }
            for version in item.versions {
                let base = version.root(default: DownloadsFolder.defaultURL)
                if version.artifacts.contains(where: {
                    LibraryFileLocation.url(for: $0, root: base)?.path.lowercased() == destination.path.lowercased()
                }) {
                    finish(store)
                    return
                }
            }
        }
        if DeletedVideoCheck.isGone(destination.path) {
            if EmptyFolderCleanup.realPath(folder.path) == folder.path { rmdir(folder.path) }
            finish(store)
            return
        }
        var info = stat()
        guard EmptyFolderCleanup.realPath(destination.path) == destination.path,
              lstat(destination.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_dev == device, info.st_ino == inode, info.st_size == size,
              FileIndex.stamp(of: destination)?.modifiedAt == modified,
              unlink(destination.path) == 0 else { return }
        rmdir(folder.path)
        finish(store)
    }

    static func recoverAll(_ store: LibraryStore, items: [MoongateCore.LibraryItem]) {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory(store), includingPropertiesForKeys: nil) else { return }
        for file in files where UUID(uuidString: file.lastPathComponent) != nil {
            guard let data = try? Data(contentsOf: file), let pending = try? JSONDecoder().decode(Self.self, from: data),
                  pending.id.uuidString == file.lastPathComponent else { continue }
            pending.recover(store, items: items)
        }
    }
}
