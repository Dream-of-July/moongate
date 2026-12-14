import Foundation

/// File isolation for a library reprocess. Translators name output subtitles
/// deterministically, so operating beside v1 would overwrite its translation.
/// Every reprocess therefore receives a sibling version directory and copies
/// only the artifacts it needs into that directory before work begins.
public enum ReprocessWorkspace {
    /// Selects the artifacts that can safely seed a local-only reprocess.
    /// `renderedVideo` is deliberately excluded from a new burn: feeding a
    /// previously caption-burned movie back to ffmpeg would stack subtitles.
    /// Older v1 records did not distinguish the two video roles; for those,
    /// a completed burn stores the rendered file first and the clean source
    /// last, so use the trailing video as the compatibility fallback.
    ///
    /// `dropsRecognizedSubtitles` is for a reprocess that recognizes speech
    /// again: the subtitles the earlier recognition made (and their
    /// translation and subtitle document) are left behind, otherwise the
    /// pipeline would find the old recognized file and reuse it.
    public static func localReprocessArtifacts(
        from version: LibraryVersion,
        requiresCleanVideo: Bool,
        dropsRecognizedSubtitles: Bool = false
    ) -> [LibraryArtifact] {
        let videos = version.artifacts.filter {
            $0.role == .video || $0.role == .renderedVideo
        }
        let cleanVideos = version.artifacts.filter { $0.role == .video }
        let mode = version.processing.configuration.subtitleMode
        let priorBurnedSubtitles = mode == "burnIn" || mode == "burnOriginal"

        let inputVideo: LibraryArtifact?
        if let clean = cleanVideos.first, !(requiresCleanVideo && priorBurnedSubtitles && cleanVideos.count > 1) {
            inputVideo = clean
        } else if requiresCleanVideo && priorBurnedSubtitles && videos.count > 1 {
            inputVideo = videos.last
        } else if !requiresCleanVideo {
            inputVideo = cleanVideos.first ?? videos.first
        } else {
            inputVideo = nil
        }

        // An export is made again from the new version when needed; copying
        // it would leave an unrecorded copy of a large file in vN.
        var result = version.artifacts.filter {
            $0.role != .video && $0.role != .renderedVideo && $0.role != .export
                && !(dropsRecognizedSubtitles && isRecognitionOutput($0))
        }
        if let inputVideo {
            result.insert(inputVideo, at: 0)
        }
        return result
    }

    /// A subtitle, its translation or its subtitle document made from speech
    /// recognition (on this Mac or in the cloud). On-screen text is read from
    /// the picture, not recognized from speech, and is never one: reading it
    /// again would cost another paid pass for the same result.
    public static func isRecognitionOutput(_ artifact: LibraryArtifact) -> Bool {
        switch artifact.role {
        case .sourceSubtitle, .translatedSubtitle, .subtitleDocument:
            let name = URL(fileURLWithPath: artifact.relativePath).lastPathComponent.lowercased()
            return name.contains(".local-asr.") || name.contains(".cloud-asr.")
        case .video, .renderedVideo, .thumbnail, .export, .screenText, .other:
            return false
        }
    }

    /// The subtitle track a reprocess hands the pipeline. `file` is the subtitle
    /// already in the version folder, nil when recognition makes a new one.
    ///
    /// The pipeline translates any track whose language is not the target one,
    /// so a finished translation that is reused as it is (a burn that failed, a
    /// new style) carries the language it was translated into: the pipeline then
    /// burns it without translating, and paying, a second time. Everything else
    /// stays "auto".
    public static func subtitleTrack(
        kind: SubtitleSourceKind,
        file: URL?,
        finishedTranslationLanguage: String?
    ) -> SubtitleChoice {
        let label: String
        switch kind {
        case .localASR: label = CoreL10n.t(L.Download.localRecognitionTrack)
        case .cloudASR: label = CoreL10n.t(L.Download.cloudRecognitionTrack)
        default: label = CoreL10n.t(L.Download.existingSubtitleTrack)
        }
        let translatedInto = finishedTranslationLanguage?.trimmingCharacters(in: .whitespacesAndNewlines)
        return SubtitleChoice(
            languageCode: translatedInto?.isEmpty == false ? translatedInto! : "auto",
            label: label,
            sourceKind: kind,
            provider: kind == .localASR ? "whisper.cpp" : "library",
            variant: "reprocess",
            metadata: file.map { ["path": $0.path] } ?? [:]
        )
    }

    /// The video to play for a version. Soft subtitles are drawn over the clean
    /// original, chosen by the same rules a re-burn uses (including v1 records
    /// that stored both videos as `.video`). When no clean video is available
    /// on disk, the burned one is returned with `hasBurnedSubtitles` so the
    /// player can turn its own subtitles off instead of stacking two layers.
    /// `exists` is injectable for tests; with no video on disk at all the
    /// preferred choice is still returned so the caller can say it moved.
    public static func playbackVideo(
        from version: LibraryVersion,
        exists: (LibraryArtifact) -> Bool = { _ in true }
    ) -> PlaybackVideoChoice? {
        let candidates = playbackVideoCandidates(from: version)
        return candidates.first { exists($0.artifact) } ?? candidates.first
    }

    /// Every video of a version in playback preference: the clean original
    /// first, then the rest in record order. A caller that finds the first
    /// one unplayable (an AV1/VP9 original, say) can fall back to the next.
    public static func playbackVideoCandidates(from version: LibraryVersion) -> [PlaybackVideoChoice] {
        let mode = version.processing.configuration.subtitleMode
        let priorBurnedSubtitles = mode == "burnIn" || mode == "burnOriginal"
        let clean = localReprocessArtifacts(from: version, requiresCleanVideo: true)
            .first { $0.role == .video || $0.role == .renderedVideo }
        var candidates: [PlaybackVideoChoice] = []
        if let clean {
            candidates.append(PlaybackVideoChoice(artifact: clean, hasBurnedSubtitles: false))
        }
        let videos = version.artifacts.filter { $0.role == .video || $0.role == .renderedVideo }
        for video in videos where video.id != clean?.id {
            // Without a clean choice, any remaining video of a burned version
            // may carry the captions (v1 did not tell them apart).
            let burned = video.role == .renderedVideo || priorBurnedSubtitles
            candidates.append(PlaybackVideoChoice(artifact: video, hasBurnedSubtitles: burned))
        }
        return candidates
    }

    public static func createVersionDirectory(
        beside sourceDirectory: URL,
        versionNumber: Int,
        fileManager: FileManager = .default
    ) throws -> URL {
        let versionsDirectory = sourceDirectory
            .appendingPathComponent(".moongate-versions", isDirectory: true)
        let identifier = UUID().uuidString.prefix(8).lowercased()
        let directory = versionsDirectory.appendingPathComponent(
            "v\(max(versionNumber, 1))-\(identifier)",
            isDirectory: true
        )
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    public static func copyArtifacts(
        _ sourceURLs: [URL],
        to destinationDirectory: URL,
        fileManager: FileManager = .default
    ) throws -> [URL] {
        try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        var copied: [URL] = []
        var seenSources = Set<String>()

        for sourceURL in sourceURLs {
            let source = sourceURL.standardizedFileURL
            guard seenSources.insert(source.path).inserted,
                  fileManager.fileExists(atPath: source.path) else {
                continue
            }

            let filename = source.lastPathComponent
            let stem = source.deletingPathExtension().lastPathComponent
            let ext = source.pathExtension
            let initialDestination = destinationDirectory.appendingPathComponent(filename)
            let destination = fileManager.fileExists(atPath: initialDestination.path)
                ? UniqueFilename.url(in: destinationDirectory, stem: stem, ext: ext)
                : initialDestination
            try fileManager.copyItem(at: source, to: destination)
            copied.append(destination)
        }

        return copied
    }
}

/// The file the built-in player opens for a version.
public struct PlaybackVideoChoice: Sendable, Equatable {
    public let artifact: LibraryArtifact
    /// The picture already carries subtitles; soft subtitles should stay off.
    public let hasBurnedSubtitles: Bool

    public init(artifact: LibraryArtifact, hasBurnedSubtitles: Bool) {
        self.artifact = artifact
        self.hasBurnedSubtitles = hasBurnedSubtitles
    }
}
