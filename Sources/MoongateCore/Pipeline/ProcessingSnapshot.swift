import Foundation

/// The immutable runtime boundary created by QueueManager.start(id:). It is
/// intentionally in-memory: it may contain a credential-bearing AppSettings
/// snapshot, so it must never be written into LibraryEnvelope/library.json.
public struct ProcessingSnapshot: Sendable {
    public let request: DownloadRequest
    public let mode: ChineseSubtitleMode
    public let settings: AppSettings
    public let skipDownload: Bool
    public let initialFiles: [URL]

    public init(
        request: DownloadRequest,
        mode: ChineseSubtitleMode,
        settings: AppSettings,
        skipDownload: Bool,
        initialFiles: [URL]
    ) {
        self.request = request
        self.mode = mode
        self.settings = settings
        self.skipDownload = skipDownload
        self.initialFiles = initialFiles
    }
}
