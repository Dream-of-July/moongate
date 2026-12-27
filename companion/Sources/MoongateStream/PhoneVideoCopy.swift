import AVFoundation
import ImageIO
import MoongateRemoteCore
import UniformTypeIdentifiers

public enum PhoneImportError: Error, Equatable, LocalizedError {
    case space, invalidVideo, unreadable, changed, save, offline, unsupported, pairingChanged, receipt, receiptLost
    case notConfigured, serviceChanged, authorization, tooLarge, network, format, noAudio, silence
    case message(String)

    public var errorDescription: String? {
        switch self {
        case .space: "iPhone 空间不足，请腾出空间后重试。"
        case .invalidVideo: "请选择这台 iPhone 能播放的 MP4、MOV 或 M4V 视频。"
        case .unreadable: "无法读取视频，请重新选择。"
        case .changed: "视频或字幕已更改，已保留现有内容。"
        case .save: "保存失败，请检查剩余空间并重试。"
        case .offline: "Mac 未连接，请检查配对和连接后重试。"
        case .unsupported: "这台 Mac 不支持接收视频，请更新后重试。"
        case .pairingChanged: "Mac 配对已更改，请重新选择处理位置。"
        case .receipt: "未能确认 Mac 是否已导入，请重试以核对结果。"
        case .receiptLost: "配对已更改，无法确认 Mac 是否已导入。请先在 Mac 上查看，再重新选择视频。"
        case .notConfigured: "请单独配置云端语音识别服务和密钥，并解锁设备。"
        case .serviceChanged: "服务配置已更改，请重新确认。"
        case .authorization: "语音识别鉴权失败，请检查密钥和模型权限。"
        case .tooLarge: "音频片段超过服务限制，请检查服务设置。"
        case .network: "无法连接语音识别服务，请检查网络后重试。"
        case .format: "语音识别响应格式有误，请检查接口和模型。"
        case .noAudio: "无法读取音轨，请检查视频是否包含声音。"
        case .silence: "没有识别出语音，请检查视频。"
        case .message(let message): message
        }
    }
}

public struct ImportedVideo: Sendable {
    public let id: String
    public let url: URL
    public let duration: Double
    private let source: KeptSpeechSource?

    init(id: String, url: URL, duration: Double, size: Int64) {
        self.id = id
        self.url = url
        self.duration = duration
        source = try? KeptSpeechSource(url: url, directoryName: url.deletingLastPathComponent().lastPathComponent,
                                       fileName: url.lastPathComponent, declaredSize: size)
    }

    public var isCurrent: Bool { source?.matches(url) == true }
}

public enum PhoneVideoCopy {
    public enum Progress: Equatable, Sendable { case copying(Double), validating }

    // SaveToPhone can clear its own .partial- folders while we are copying.
    private static let prefix = ".phone-import-"

    public static func cleanInterrupted(in root: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
    }

    /// Marks a video whose cover is a frame of its own file on this phone.
    public static let coverRevision = "phone-frame"

    /// A frame past any opening black, no wider than asked, as JPEG.
    public static func cover(_ url: URL, width: Int) async throws -> Data {
        let video = asset(url)
        let maker = AVAssetImageGenerator(asset: video)
        maker.appliesPreferredTrackTransform = true
        maker.maximumSize = CGSize(width: width, height: 0)
        let duration = try await video.load(.duration).seconds
        let (frame, _) = try await maker.image(at: CMTime(seconds: min(duration * 0.1, 10), preferredTimescale: 600))
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw PhoneImportError.unreadable
        }
        CGImageDestinationAddImage(output, frame, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw PhoneImportError.unreadable }
        return data as Data
    }

    static func asset(_ url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
    }

    /// The commit closure writes the manifest and renames the entire directory in one step.
    public static func run(_ source: URL, root: URL, available: Int64,
                           progress: @MainActor @Sendable (Progress) -> Void,
                           keep: @MainActor @Sendable (RemoteItem, RemoteFile, URL) throws -> URL) async throws -> ImportedVideo {
        try Task.checkCancellation()
        let ext = source.pathExtension.lowercased()
        guard source.isFileURL, PlaybackChoice.playableContainers.contains(ext) else { throw PhoneImportError.invalidVideo }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        guard let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize, size > 0 else {
            throw PhoneImportError.unreadable
        }
        guard size <= Int64.max - SaveToPhone.spareBytes,
              SaveToPhone.fits(size: Int64(size), available: available) else { throw PhoneImportError.space }
        let fm = FileManager.default
        let folder = root.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        let name = source.lastPathComponent
        guard !name.contains("/"), !name.contains("\\"), !name.contains("\0") else { throw PhoneImportError.invalidVideo }
        let copy = folder.appendingPathComponent(name)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: folder) }
            guard let input = try? FileHandle(forReadingFrom: source) else { throw PhoneImportError.unreadable }
            defer { try? input.close() }
            guard fm.createFile(atPath: copy.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw PhoneImportError.save
            }
            let output = try FileHandle(forWritingTo: copy)
            do {
                defer { try? output.close() }
                var written = 0
                while true {
                    try Task.checkCancellation()
                    let chunk: Data?
                    do { chunk = try input.read(upToCount: 256 * 1024) }
                    catch { throw PhoneImportError.unreadable }
                    guard let chunk, !chunk.isEmpty else { break }
                    guard chunk.count <= size - written else { throw PhoneImportError.changed }
                    try output.write(contentsOf: chunk)
                    written += chunk.count
                    await progress(.copying(Double(written) / Double(size)))
                }
                guard written == size else { throw PhoneImportError.changed }
                try output.synchronize()
            }
            try Task.checkCancellation()
            await progress(.validating)
            let asset = asset(copy)
            guard (try? await asset.load(.isPlayable)) == true,
                  (try? await asset.load(.hasProtectedContent)) == false,
                  let track = try? await asset.loadTracks(withMediaType: .video).first,
                  (try? await track.load(.isDecodable)) == true,
                  let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0
            else { throw PhoneImportError.invalidVideo }
            let now = Date()
            let file = RemoteFile(id: UUID().uuidString, name: name, role: .original, size: Int64(size), container: ext)
            let item = RemoteItem(id: "phone-" + UUID().uuidString, title: source.deletingPathExtension().lastPathComponent,
                                  addedAt: now, updatedAt: now, duration: duration, files: [file], coverRevision: coverRevision, canReprocess: false)
            return try await MainActor.run {
                try Task.checkCancellation()
                return ImportedVideo(id: item.id, url: try keep(item, file, folder), duration: duration, size: file.size)
            }
        } catch {
            try Task.checkCancellation()
            if let issue = error as? PhoneImportError { throw issue }
            if (error as? CocoaError)?.code == .fileWriteOutOfSpace || (error as? POSIXError)?.code == .ENOSPC {
                throw PhoneImportError.space
            }
            throw PhoneImportError.save
        }
    }
}
