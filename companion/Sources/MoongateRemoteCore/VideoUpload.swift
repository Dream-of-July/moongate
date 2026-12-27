import Darwin
import Foundation

/// The transport supplies a bounded read, returning empty data only at FIN.
/// No destination or file-system name is accepted over the wire.
public struct VideoUpload: Sendable {
    public static let reserveBytes: Int64 = 512 * 1024 * 1024
    public static let idleSeconds: Double = 30
    public let request: UploadRequest
    public let itemID: UUID
    public let check: PairingCheck
    let ready: @Sendable () async throws -> Void
    let read: @Sendable () async throws -> Data

    public static let invalidVideo = RemoteFailure(.badRequest, "文件不是支持的视频格式")
    static let noSpace = RemoteFailure(.refused, "Mac 可用空间不足，请腾出空间后再试")
    static let wrongLength = RemoteFailure(.badRequest, "收到的视频长度与声明不符，请重新上传")
    private static let folderName = ".moongate-uploads"

    /// Resolve no symlinks under the host-selected root, even on restart.
    private static func staging(in root: URL, create: Bool) throws -> URL {
        let root = root.standardizedFileURL
        guard root.path != "/", root.resolvingSymlinksInPath().path == root.path else {
            throw RemoteFailure(.refused, "Mac 上的导入目录不可用")
        }
        let folder = root.appendingPathComponent(folderName, isDirectory: true)
        if create {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              folder.resolvingSymlinksInPath().path == folder.path else {
            throw RemoteFailure(.refused, "Mac 上的导入目录不可用")
        }
        return folder
    }

    /// Run once after claiming ownership of the Mac library, before serving.
    public static func cleanInterrupted(in root: URL) {
        guard let folder = try? staging(in: root, create: false),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasSuffix(".part") && UUID(uuidString: String(name.dropLast(5))) != nil {
            let path = folder.appendingPathComponent(name).path
            var info = stat()
            if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG { unlink(path) }
        }
    }

    public static func availableBytes(_ folder: URL) throws -> Int64 {
        let values = try FileManager.default.attributesOfFileSystem(forPath: folder.path)
        guard let free = values[.systemFreeSize] as? NSNumber else { throw noSpace }
        return free.int64Value
    }

    /// Keep the partial file on the destination volume. The consumer can
    /// atomically promote it; every other exit (including a throw) discards it.
    public func receive(in root: URL,
                        space: @Sendable (URL) throws -> Int64 = { try availableBytes($0) },
                        consume: (URL) async throws -> UploadReply) async throws -> UploadReply {
        try check()
        let folder = try Self.staging(in: root, create: true)
        var remaining = request.byteCount
        func checkSpace() throws {
            guard try space(folder) >= remaining + Self.reserveBytes else { throw Self.noSpace }
        }
        try checkSpace()
        let name = UUID().uuidString + ".part"
        let partial = folder.appendingPathComponent(name)
        let directory = open(folder.path, O_DIRECTORY | O_NOFOLLOW | O_RDONLY)
        guard directory >= 0 else { throw RemoteFailure(.refused, "Mac 上的导入目录不可用") }
        defer { close(directory) }
        let fd = openat(directory, name, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0o600)
        guard fd >= 0 else { throw RemoteFailure(.hostError, "Mac 无法暂存视频") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var original = stat()
        guard fstat(fd, &original) == 0 else { throw RemoteFailure(.hostError, "Mac 无法暂存视频") }
        func isOriginal() -> Bool {
            var current = stat()
            return fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0
                && original.st_dev == current.st_dev && original.st_ino == current.st_ino
        }
        defer { if isOriginal() { unlinkat(directory, name, 0) } }
        do {
            try check()
            try await ready()
            var sinceCheck = 0
            while true {
                try check()
                let chunk = try await read()
                try check()
                if chunk.isEmpty { break }
                guard chunk.count <= RemoteProtocol.chunkSize, chunk.count <= remaining else { throw Self.wrongLength }
                try file.write(contentsOf: chunk)
                remaining -= Int64(chunk.count)
                sinceCheck += chunk.count
                if sinceCheck >= 8 << 20 {
                    try checkSpace()
                    sinceCheck = 0
                }
            }
            guard remaining == 0 else { throw Self.wrongLength }
            try file.synchronize()
            try file.close()
            try checkSpace()
        } catch {
            try? file.close()
            if (error as? CocoaError)?.code == .fileWriteOutOfSpace { throw Self.noSpace }
            throw error
        }
        try check()
        guard isOriginal(), try Self.staging(in: root, create: false) == folder else { throw Self.invalidVideo }
        return try await consume(partial)
    }
}
