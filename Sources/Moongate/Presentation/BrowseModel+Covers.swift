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
}
