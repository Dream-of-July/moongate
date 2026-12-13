import Foundation
import MoongateCore

/// What a burned export of an item's current version needs, checked before
/// anything starts: the clean original, the subtitle, and room on the disk.
struct BurnedExportPlan: Equatable {
    let versionID: UUID
    let video: URL
    let subtitle: URL
    /// The SRT to burn in place of `subtitle` when the version has
    /// corrections the file does not carry (M3c); nil burns the file itself.
    var subtitleText: String? = nil
    /// The translations of on-screen text and the term glosses to burn with
    /// the subtitles, as the player's two switches have them; nil for a video
    /// without any, which burns exactly as before.
    var overlay: BurnOverlay? = nil

    enum Refusal: Error, Equatable {
        /// No clean original or no subtitle on disk.
        case unavailable
        case notEnoughSpace(BurnSpaceCheck.Shortfall)
    }

    static func make(
        item: MoongateCore.LibraryItem,
        root: URL,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
        fileSize: (URL) -> Int64? = { url in
            (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        },
        available: (URL) -> Int64? = BurnSpaceCheck.availableCapacity,
        volume: (URL) -> String? = BurnSpaceCheck.volumeIdentifier,
        read: (URL) -> String? = SubtitleDocument.readText,
        loadScreenText: (URL) -> ScreenTextDocument? = ScreenTextDocument.load,
        includeScreenText: Bool = ScreenTextPreferences.showsScreenText(),
        includeGlosses: Bool = ScreenTextPreferences.showsGlosses()
    ) -> Result<BurnedExportPlan, Refusal> {
        guard let version = item.latestVersion else { return .failure(.unavailable) }
        // `root` is the default folder; the version's own folder wins.
        let versionRoot = version.root(default: root)
        let resolve = { LibraryFileLocation.url(for: $0, root: versionRoot) }
        guard let videoArtifact = BurnedExport.cleanVideo(in: version),
              let video = resolve(videoArtifact), exists(video),
              let subtitle = BurnedExport.subtitle(in: version, resolve: resolve, exists: exists) else {
            return .failure(.unavailable)
        }
        let size = fileSize(video) ?? videoArtifact.size ?? 0
        if let shortfall = BurnSpaceCheck.shortfall(
            sourceSize: size,
            destinationDirectory: video.deletingLastPathComponent(),
            temporaryDirectory: temporaryDirectory,
            available: available,
            volume: volume
        ) {
            return .failure(.notEnoughSpace(shortfall))
        }
        let document = SubtitleRevisionFiles.load(for: version, resolve: resolve, read: read)?.document
        return .success(BurnedExportPlan(
            versionID: version.id,
            video: video,
            subtitle: subtitle,
            subtitleText: correctedText(
                document: document, version: version, subtitle: subtitle, resolve: resolve, read: read
            ),
            overlay: overlay(
                document: document,
                version: version,
                subtitle: subtitle,
                resolve: resolve,
                loadScreenText: loadScreenText,
                includeScreenText: includeScreenText,
                includeGlosses: includeGlosses
            )
        ))
    }

    /// What is burned besides the subtitles. Only a translated subtitle has
    /// on-screen text and glosses, in the file beside it.
    static func overlay(
        document: SubtitleDocument?,
        version: LibraryVersion,
        subtitle: URL,
        resolve: (LibraryArtifact) -> URL?,
        loadScreenText: (URL) -> ScreenTextDocument?,
        includeScreenText: Bool,
        includeGlosses: Bool
    ) -> BurnOverlay? {
        guard includeScreenText || includeGlosses,
              isTranslated(subtitle, in: version, resolve: resolve) else { return nil }
        return BurnOverlay.make(
            document: BurnOverlay.screenTextDocument(
                in: version, subtitle: subtitle, resolve: resolve, load: loadScreenText
            ),
            cues: document.map(BurnOverlay.cues(of:)) ?? [],
            includeScreenText: includeScreenText,
            includeGlosses: includeGlosses
        )
    }

    private static func isTranslated(
        _ subtitle: URL,
        in version: LibraryVersion,
        resolve: (LibraryArtifact) -> URL?
    ) -> Bool {
        version.artifacts.contains {
            $0.role == .translatedSubtitle && resolve($0)?.standardizedFileURL == subtitle.standardizedFileURL
        }
    }

    /// The corrections the burn must carry, when `subtitle` lacks them: the
    /// picture then matches the player, and the inspector's stale line is
    /// only cleared by a video that really has them.
    static func correctedText(
        document: SubtitleDocument?,
        version: LibraryVersion,
        subtitle: URL,
        resolve: (LibraryArtifact) -> URL?,
        read: (URL) -> String?
    ) -> String? {
        guard let document, document.hasRevisions else { return nil }
        let kind: SubtitleRevisionFiles.Kind = isTranslated(subtitle, in: version, resolve: resolve)
            ? .translated : .source
        return SubtitleRevisionFiles.burnText(for: document, subtitle: subtitle, kind: kind, read: read)
    }

    /// The one line shown when the export cannot start.
    @MainActor
    static func message(for refusal: Refusal) -> String {
        switch refusal {
        case .unavailable:
            return CoreL10n.t(L.Export.burnUnavailable)
        case .notEnoughSpace(let shortfall):
            let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            return CoreL10n.t(
                shortfall.isTemporaryVolume ? L.Export.notEnoughTemporarySpace : L.Export.notEnoughSpace,
                format(shortfall.required),
                format(shortfall.available)
            )
        }
    }

    /// The record of a finished export: the new file as `versionID`'s
    /// `.export`, earlier exports of that version replaced. The earlier
    /// files, to move to the Trash, come back with it. Nil when the version
    /// is gone.
    static func record(
        output: URL,
        in item: MoongateCore.LibraryItem,
        versionID: UUID,
        root: URL
    ) throws -> (item: MoongateCore.LibraryItem, replaced: [URL])? {
        let root = item.versions.first { $0.id == versionID }?.root(default: root) ?? root
        guard let relativePath = LibraryArtifactRelinker.managedRelativePath(for: output, within: root) else {
            throw LibraryArtifactRelinkError.outsideManagedDirectory
        }
        let values = try? output.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let artifact = try LibraryArtifact(
            role: .export,
            relativePath: relativePath,
            size: values?.fileSize.map(Int64.init),
            modifiedAt: values?.contentModificationDate
        )
        guard let recorded = BurnedExport.recording(artifact, in: item, versionID: versionID) else { return nil }
        let stillListed = Set(recorded.item.versions.flatMap(\.artifacts).map(\.relativePath))
        let replaced = recorded.replaced
            .filter { !stillListed.contains($0.relativePath) }
            .compactMap { LibraryFileLocation.url(for: $0, root: root) }
        return (recorded.item, replaced)
    }
}
