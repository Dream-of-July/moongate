import Foundation

/// A video with the subtitles burned in, made afterwards from a finished
/// version: the clean original plus the subtitles the version already has.
/// It reads files and never changes them, so it is recorded under the same
/// version as an `.export`, not as a new version.
public enum BurnedExport {
    /// The subtitle file to burn: the translated subtitle when there is one
    /// (the configured target language first, then the newest copy), else the
    /// source subtitle (SRT before VTT). These are the same files a download
    /// that burns would have used, so the picture matches.
    public static func subtitle(
        in version: LibraryVersion,
        resolve: (LibraryArtifact) -> URL?,
        exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> URL? {
        func files(_ role: LibraryArtifactRole) -> [URL] {
            version.artifacts
                .filter { $0.role == role }
                .compactMap(resolve)
                .filter { ["srt", "vtt"].contains($0.pathExtension.lowercased()) && exists($0) }
        }
        let translated = files(.translatedSubtitle)
        if !translated.isEmpty {
            let target = version.processing.configuration.targetLanguage?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let matching = target.isEmpty ? [] : translated.filter {
                $0.lastPathComponent.lowercased().contains(".\(target).")
            }
            // A reprocess copies older translations first, so the last one is the newest.
            return matching.last ?? translated.last
        }
        let sources = files(.sourceSubtitle)
        return sources.first { $0.pathExtension.lowercased() == "srt" } ?? sources.first
    }

    /// The clean video to burn onto, never one that already carries subtitles.
    public static func cleanVideo(in version: LibraryVersion) -> LibraryArtifact? {
        guard let choice = ReprocessWorkspace.playbackVideo(from: version), !choice.hasBurnedSubtitles else {
            return nil
        }
        return choice.artifact
    }

    /// An SRT the burner can read. A VTT is cleaned into SRT the way the
    /// download path does it, inside `workDirectory`, so nothing is written
    /// beside the person's files.
    public static func burnableSubtitle(_ subtitle: URL, workDirectory: URL) throws -> URL {
        guard subtitle.pathExtension.lowercased() != "srt" else { return subtitle }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        let copy = workDirectory.appendingPathComponent(subtitle.lastPathComponent)
        if fileManager.fileExists(atPath: copy.path) { try fileManager.removeItem(at: copy) }
        try fileManager.copyItem(at: subtitle, to: copy)
        return try cleanSRTFile(at: copy).output
    }

    /// The item with `artifact` recorded under `versionID` as its export.
    /// Earlier exports of that version are returned so their files can go
    /// once the new one is recorded. Nil when the version is gone.
    public static func recording(
        _ artifact: LibraryArtifact,
        in item: LibraryItem,
        versionID: UUID
    ) -> (item: LibraryItem, replaced: [LibraryArtifact])? {
        guard let index = item.versions.firstIndex(where: { $0.id == versionID }) else { return nil }
        var updated = item
        let replaced = updated.versions[index].artifacts.filter {
            $0.role == .export && $0.relativePath != artifact.relativePath
        }
        updated.versions[index].artifacts.removeAll { $0.role == .export }
        updated.versions[index].artifacts.append(artifact)
        return (updated, replaced)
    }
}

// MARK: - Disk space

/// Whether there is room to burn a video. The burner writes into a temporary
/// folder and moves the result next to the original, so both places need
/// room for the new file; on the same disk the move costs nothing.
public enum BurnSpaceCheck {
    /// A burned video is about the size of its source; leave room for more.
    public static let sourceMultiplier = 1.5

    public struct Shortfall: Equatable, Sendable {
        public let required: Int64
        public let available: Int64
        /// The temporary folder's disk, not the library's, is the one short.
        public let isTemporaryVolume: Bool

        public init(required: Int64, available: Int64, isTemporaryVolume: Bool) {
            self.required = required
            self.available = available
            self.isTemporaryVolume = isTemporaryVolume
        }
    }

    public static func estimatedOutputSize(sourceSize: Int64) -> Int64 {
        Int64((Double(max(sourceSize, 0)) * sourceMultiplier).rounded(.up))
    }

    /// Nil when there is room, or when a disk does not say how much it has.
    public static func shortfall(
        sourceSize: Int64,
        destinationDirectory: URL,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        available: (URL) -> Int64? = availableCapacity,
        volume: (URL) -> String? = volumeIdentifier
    ) -> Shortfall? {
        let required = estimatedOutputSize(sourceSize: sourceSize)
        let destinationVolume = volume(destinationDirectory)
        let sameVolume = destinationVolume != nil && destinationVolume == volume(temporaryDirectory)
        if !sameVolume, let free = available(temporaryDirectory), free < required {
            return Shortfall(required: required, available: free, isTemporaryVolume: true)
        }
        if let free = available(destinationDirectory), free < required {
            return Shortfall(required: required, available: free, isTemporaryVolume: false)
        }
        return nil
    }

    /// Free space the system would give an important task, of the disk that
    /// holds `url` (or its nearest existing parent).
    public static func availableCapacity(_ url: URL) -> Int64? {
        guard let existing = nearestExisting(url),
              let values = try? existing.resourceValues(
                  forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
              ) else {
            return nil
        }
        return capacity(
            importantUsage: values.volumeAvailableCapacityForImportantUsage,
            plain: values.volumeAvailableCapacity
        )
    }

    /// The free space to check against. The startup disk answers the "important usage"
    /// question (it counts purgeable space as free); other disks can answer 0 there: a
    /// 40 MB disk image did, as HFS+, APFS and exFAT alike, with 39 MB free. That 0 is
    /// not "full", so the plain free space, which every disk reports, is used then.
    static func capacity(importantUsage: Int64?, plain: Int?) -> Int64? {
        if let importantUsage, importantUsage > 0 { return importantUsage }
        if let plain { return Int64(plain) }
        return importantUsage
    }

    public static func volumeIdentifier(_ url: URL) -> String? {
        guard let existing = nearestExisting(url),
              let values = try? existing.resourceValues(forKeys: [.volumeIdentifierKey]),
              let identifier = values.volumeIdentifier else {
            return nil
        }
        return String(describing: identifier)
    }

    private static func nearestExisting(_ url: URL) -> URL? {
        var candidate = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: candidate.path) {
            let parent = candidate.deletingLastPathComponent()
            guard parent.path != candidate.path else { return nil }
            candidate = parent
        }
        return candidate
    }
}
