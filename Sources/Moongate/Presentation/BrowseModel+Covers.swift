import Foundation
import MoongateCore

extension BrowseModel {
    /// The file a cover frame is taken from: the original download, else the
    /// copy with subtitles in the picture. Nothing here touches the disk; the
    /// cover loader checks that the file exists, off the main thread.
    static func coverVideoURL(for item: MoongateCore.LibraryItem, in workspace: LibraryWorkspaceModel) -> URL? {
        let artifacts = item.latestVersion?.artifacts ?? []
        guard let artifact = artifacts.first(where: { $0.role == .video })
            ?? artifacts.first(where: { $0.role == .renderedVideo }) else { return nil }
        return workspace.absoluteURL(for: artifact)
    }

    /// The cover the main window already has on disk: the site's picture, else
    /// the frame taken from the video. Nothing is fetched or decoded here.
    @MainActor
    static func cachedCoverData(for item: MoongateCore.LibraryItem, in workspace: LibraryWorkspaceModel) async -> Data? {
        if let text = item.thumbnail?.urlString, let url = URL(string: text), !url.isFileURL,
           let data = await CoverDiskCache.shared.data(for: CoverCacheKey.remote(url)) {
            return data
        }
        guard let fileURL = coverVideoURL(for: item, in: workspace) else { return nil }
        let modifiedAt = await Task.detached(priority: .utility) {
            (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }.value
        guard let modifiedAt else { return nil }
        return await CoverDiskCache.shared.data(for: CoverCacheKey.videoFrame(fileURL: fileURL, modifiedAt: modifiedAt))
    }
}
