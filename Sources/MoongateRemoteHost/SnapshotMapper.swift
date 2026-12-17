import CryptoKit
import Foundation
import MoongateCore
import MoongateRemoteCore

/// Turns the library into what the phone shows. Pure over the records and the
/// files found for them, so the state rules and the revision are tested.
public enum SnapshotMapper {
    /// A video the phone may play, with what it shows.
    public struct PlayableFile: Sendable, Equatable {
        public var file: HostArtifactFile
        public var role: RemoteFile.Role

        public init(file: HostArtifactFile, role: RemoteFile.Role) {
            self.file = file
            self.role = role
        }
    }

    /// The videos the phone can play, in the Mac player's order: the clean
    /// original first, then the copies with subtitles in the picture
    /// (`ReprocessWorkspace.playbackVideoCandidates`, which also reads older
    /// records that stored both as `.video`).
    public static func playableFiles(_ record: HostLibraryRecord) -> [PlayableFile] {
        guard let version = record.item.phoneVersion else { return [] }
        // Still downloading (or picking up after a force quit): what is on
        // disk is not the whole video yet. Later steps work on a whole one,
        // which plays while they run.
        if version.processing.state.isActive, [.download, .recovery].contains(version.processing.stage) { return [] }
        var byID: [UUID: HostArtifactFile] = [:]
        for file in record.files where byID[file.artifact.id] == nil { byID[file.artifact.id] = file }
        return ReprocessWorkspace.playbackVideoCandidates(from: version).compactMap { choice in
            byID[choice.artifact.id].map { PlayableFile(file: $0, role: choice.hasBurnedSubtitles ? .burned : .original) }
        }
    }

    /// The video a cover is taken from, as the Mac's grid picks it: the
    /// download, else the burned copy.
    public static func coverArtifact(_ item: LibraryItem) -> LibraryArtifact? {
        let artifacts = item.phoneVersion?.artifacts ?? []
        return artifacts.first { $0.role == .video } ?? artifacts.first { $0.role == .renderedVideo }
    }

    public static func coverFile(_ record: HostLibraryRecord) -> HostArtifactFile? {
        guard let artifact = coverArtifact(record.item) else { return nil }
        return record.files.first { $0.artifact.id == artifact.id }
    }

    public static func item(_ record: HostLibraryRecord, files: [RemoteFile], duration: Double?, task: RemoteTask?) -> RemoteItem {
        let item = record.item
        let state = state(record, hasPlayableFile: !files.isEmpty)
        return RemoteItem(
            id: item.id.uuidString,
            title: item.title,
            site: item.source.flatMap { SiteName.of($0.urlString) },
            addedAt: item.createdAt,
            updatedAt: item.updatedAt,
            isPinned: item.isPinned,
            tags: item.tags,
            duration: duration,
            state: state,
            stage: stage(record, state: state, task: task),
            progress: state == .processing ? clamped(task?.progress ?? record.processing?.progress) : nil,
            files: files,
            subtitleTracks: subtitleTracks(record.item),
            hasScreenText: (record.item.phoneVersion?.artifacts ?? []).contains { $0.role == .screenText },
            coverRevision: coverRevision(record.item),
            sourceURL: webPage(item),
            canReprocess: canReprocess(record)
        )
    }

    /// The Mac's own rule for offering 重新处理 (`browseItemFacts.canReprocess`):
    /// nothing works on the item and its latest version has a video. The
    /// Mac checks again, with more, when the phone asks.
    public static func canReprocess(_ record: HostLibraryRecord) -> Bool {
        guard record.processing?.state.isActive != true else { return false }
        return record.item.latestVersion?.artifacts.contains { $0.role == .video || $0.role == .renderedVideo } == true
    }

    /// The link the Mac's Copy Link gives (`copyableSourceLink`): the
    /// library keeps links without their query, so one that no longer names
    /// the video (YouTube's /watch without ?v=) is not offered at all.
    /// Imported videos have no source.
    static func webPage(_ item: LibraryItem) -> URL? {
        guard let source = item.source, source.supportsRestart else { return nil }
        return URL(string: source.urlString)
    }

    /// Whether the phone can watch it, is waiting on it, or should look at it.
    /// A video that is on disk plays, even when a later step did not finish.
    public static func state(_ record: HostLibraryRecord, hasPlayableFile: Bool) -> RemoteItem.State {
        guard let processing = record.processing else { return hasPlayableFile ? .ready : .failed }
        switch processing.state {
        case .queued, .cancelling, .downloading, .transcribing, .translating, .transcoding, .burning:
            return .processing
        case .completed, .partialSuccess:
            return hasPlayableFile ? .ready : .needsAttention
        case .needsAttention, .interrupted:
            return .needsAttention
        case .failed:
            return hasPlayableFile ? .ready : .failed
        case .cancelled:
            // Cancelled before the video was finished, the file on disk is
            // what the download left: part of it, or an original not yet
            // converted, which plays as a still picture with only its sound.
            // The Mac offers it again rather than playing it; so does the
            // phone. Cancelled later, the video itself is whole.
            switch processing.stage {
            case .download, .transcode, .recovery: return .failed
            case .transcribe, .translate, .burning, .complete: return hasPlayableFile ? .ready : .failed
            }
        }
    }

    static func stage(_ record: HostLibraryRecord, state: RemoteItem.State, task: RemoteTask?) -> RemoteStage? {
        switch state {
        case .ready: return nil
        case .failed: return record.processing?.state == .cancelled ? .cancelled : .failed
        case .needsAttention: return .needsAttention
        case .processing:
            if let task { return task.stage }
            guard let processing = record.processing else { return nil }
            if processing.state == .queued { return .queued }
            if processing.state == .cancelling { return .cancelled }
            switch processing.stage {
            case .download: return .downloading
            case .transcribe: return .recognizing
            case .translate: return .translating
            case .transcode: return .converting
            case .burning: return .burning
            case .complete: return .done
            case .recovery: return .preparing
            }
        }
    }

    /// One track: the item's subtitle as the library loads it. Read from the
    /// records only; documents are not opened for a snapshot.
    static func subtitleTracks(_ item: LibraryItem) -> [RemoteSubtitleTrack] {
        guard let version = item.phoneVersion else { return [] }
        let roles = Set(version.artifacts.map(\.role))
        guard roles.contains(.subtitleDocument) || roles.contains(.translatedSubtitle) || roles.contains(.sourceSubtitle) else {
            return []
        }
        let configuration = version.processing.configuration
        let translates = configuration.subtitleMode.flatMap(ChineseSubtitleMode.init(rawValue:))?.requiresTranslation
            ?? roles.contains(.translatedSubtitle)
        let target = translates ? configuration.targetLanguage.flatMap { $0.isEmpty ? nil : $0 } : nil
        return [RemoteSubtitleTrack(originalLanguage: nil, targetLanguage: target)]
    }

    /// Changes when the cover would: a new thumbnail or a new cover video.
    static func coverRevision(_ item: LibraryItem) -> String? {
        var parts: [String] = []
        if let thumbnail = item.thumbnail?.urlString { parts.append(thumbnail) }
        if let artifact = coverArtifact(item) {
            parts.append(artifact.id.uuidString)
            parts.append(artifact.size.map { "\($0)" } ?? "")
            parts.append(artifact.modifiedAt.map { "\(FileIndex.milliseconds($0))" } ?? "")
        }
        guard !parts.isEmpty else { return nil }
        return shortHash(parts.joined(separator: "|"))
    }

    /// Changes when anything the phone shows changes, but not with progress,
    /// so a running download does not make the phone reload the library.
    /// Reads only the records (no file is resolved or opened), so it is cheap
    /// enough to work out on the main actor twice a second.
    public static func revision(_ records: [HostLibraryRecord]) -> String {
        var hasher = SHA256()
        for record in records {
            let item = record.item
            var line = [
                item.id.uuidString,
                item.title,
                "\(FileIndex.milliseconds(item.updatedAt))",
                item.isPinned ? "p" : "",
                item.tags.joined(separator: ","),
                item.source?.urlString ?? "",
                record.processing.map { "\($0.state.rawValue)/\($0.stage.rawValue)" } ?? "",
                coverRevision(item) ?? "",
                item.phoneVersion?.subtitlesRevisedAt.map { "\(FileIndex.milliseconds($0))" } ?? "",
                // Follows the latest version, which the phone's files may not.
                canReprocess(record) ? "r" : "",
            ]
            for artifact in item.phoneVersion?.artifacts ?? [] {
                line.append("\(artifact.id.uuidString):\(artifact.role.rawValue):\(artifact.size ?? -1):\(artifact.modifiedAt.map { FileIndex.milliseconds($0) } ?? -1)")
            }
            hasher.update(data: Data((line.joined(separator: "\u{1}") + "\u{2}").utf8))
        }
        return hasher.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func shortHash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func clamped(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(max(value, 0), 1)
    }
}
