import Foundation
import MoongateCore
import MoongateRemoteCore
@testable import MoongateRemoteHost
import XCTest

/// What the phone's library shows for an item, and when it has to reload.
final class SnapshotMapperTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/Library/Moongate/v1", isDirectory: true)

    private func item(
        state: LibraryItemState,
        stage: LibraryProcessingStage = .complete,
        progress: Double = 1,
        mode: String? = "srtOnly",
        target: String? = "zh-Hans",
        artifacts: [LibraryArtifact],
        title: String = "Video",
        id: UUID = UUID()
    ) -> MoongateCore.LibraryItem {
        let processing = ProcessingSummary(
            state: state, stage: stage, progress: progress,
            configuration: LibraryProcessingConfiguration(subtitleMode: mode, targetLanguage: target),
            updatedAt: Date(timeIntervalSince1970: 10)
        )
        let version = LibraryVersion(number: 1, processing: processing, artifacts: artifacts, createdAt: Date(timeIntervalSince1970: 5))
        return MoongateCore.LibraryItem(
            id: id, title: title, source: LibrarySourceDescriptor(urlString: "https://www.youtube.com/watch?v=x"),
            versions: [version], createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2)
        )
    }

    private func record(_ item: MoongateCore.LibraryItem, live: ProcessingSummary? = nil) -> HostLibraryRecord {
        let files = (item.latestVersion?.artifacts ?? []).map {
            HostArtifactFile(artifact: $0, url: root.appendingPathComponent($0.relativePath), root: root)
        }
        return HostLibraryRecord(item: item, live: live, files: files)
    }

    func testAVideoOnDiskPlaysEvenWhenALaterStepFailed() throws {
        let video = try LibraryArtifact(role: .video, relativePath: "video.mp4", size: 10)
        let failed = record(item(state: .failed, artifacts: [video]))
        XCTAssertEqual(SnapshotMapper.state(failed, hasPlayableFile: true), .ready)
        XCTAssertEqual(SnapshotMapper.state(failed, hasPlayableFile: false), .failed)

        let done = record(item(state: .completed, artifacts: [video]))
        XCTAssertEqual(SnapshotMapper.state(done, hasPlayableFile: true), .ready)
        XCTAssertEqual(SnapshotMapper.state(done, hasPlayableFile: false), .needsAttention, "Finished, but the file is gone")

        let running = record(item(state: .downloading, stage: .download, progress: 0.3, artifacts: []))
        XCTAssertEqual(SnapshotMapper.state(running, hasPlayableFile: false), .processing)
        XCTAssertEqual(SnapshotMapper.state(record(item(state: .interrupted, artifacts: [video])), hasPlayableFile: true), .needsAttention)
    }

    /// Cancelled while it was still being downloaded or converted, what is
    /// on disk is not the video: the phone says 已取消 and offers no Play,
    /// as the Mac does. Cancelled later, the finished video still plays.
    func testAVideoCancelledBeforeItWasFinishedDoesNotPlay() throws {
        let video = try LibraryArtifact(role: .video, relativePath: "video.mp4", size: 10)
        for stage in [LibraryProcessingStage.download, .transcode] {
            let cancelled = record(item(state: .cancelled, stage: stage, progress: 0.5, artifacts: [video]))
            XCTAssertEqual(SnapshotMapper.state(cancelled, hasPlayableFile: true), .failed, "\(stage)")
            XCTAssertEqual(SnapshotMapper.stage(cancelled, state: .failed, task: nil), .cancelled, "\(stage)")
        }
        let later = record(item(state: .cancelled, stage: .translate, progress: 0.5, artifacts: [video]))
        XCTAssertEqual(SnapshotMapper.state(later, hasPlayableFile: true), .ready)
        XCTAssertEqual(SnapshotMapper.state(later, hasPlayableFile: false), .failed)
        let failed = record(item(state: .failed, stage: .download, artifacts: []))
        XCTAssertEqual(SnapshotMapper.stage(failed, state: .failed, task: nil), .failed, "A failure still says so")
    }

    func testAProcessingItemShowsItsStageAndProgress() throws {
        let running = record(item(state: .translating, stage: .translate, progress: 0.4, artifacts: []))
        let mapped = SnapshotMapper.item(running, files: [], duration: nil, task: nil)
        XCTAssertEqual(mapped.state, .processing)
        XCTAssertEqual(mapped.stage, .translating)
        XCTAssertEqual(mapped.progress, 0.4)
        XCTAssertEqual(mapped.site, "YouTube")

        let queued = record(item(state: .queued, stage: .download, progress: 0, artifacts: []))
        XCTAssertEqual(SnapshotMapper.item(queued, files: [], duration: nil, task: nil).stage, .queued)
    }

    func testTheCleanVideoComesFirstAndTheBurnedCopyIsMarked() throws {
        let clean = try LibraryArtifact(role: .video, relativePath: "video.mp4")
        let burned = try LibraryArtifact(role: .renderedVideo, relativePath: "video.burned.mp4")
        let subtitle = try LibraryArtifact(role: .subtitleDocument, relativePath: "video.subtitles.json")
        let export = try LibraryArtifact(role: .export, relativePath: "export.mp4")
        let files = SnapshotMapper.playableFiles(record(item(state: .completed, mode: "burnIn", artifacts: [burned, subtitle, clean, export])))
        XCTAssertEqual(files.map(\.file.artifact.id), [clean.id, burned.id])
        XCTAssertEqual(files.map(\.role), [.original, .burned])
    }

    /// Processing again adds the new version at once and copies the video
    /// into it; until it is done the phone keeps playing the finished one.
    func testWhileAVideoIsProcessedAgainThePhoneWatchesTheFinishedVersion() throws {
        let oldVideo = try LibraryArtifact(role: .video, relativePath: "v1/video.mp4", size: 10)
        let oldSubtitles = try LibraryArtifact(role: .subtitleDocument, relativePath: "v1/video.subtitles.json")
        let copied = try LibraryArtifact(role: .video, relativePath: "v2/video.mp4", size: 10)
        func summary(_ state: LibraryItemState, _ stage: LibraryProcessingStage) -> ProcessingSummary {
            ProcessingSummary(
                state: state, stage: stage, progress: state.isActive ? 0.4 : 1,
                configuration: LibraryProcessingConfiguration(subtitleMode: "srtOnly", targetLanguage: "zh-Hans"),
                updatedAt: Date(timeIntervalSince1970: 10)
            )
        }
        let first = LibraryVersion(number: 1, processing: summary(.completed, .complete), artifacts: [oldVideo, oldSubtitles], createdAt: Date(timeIntervalSince1970: 5))
        var second = LibraryVersion(number: 2, processing: summary(.transcribing, .transcribe), artifacts: [copied], createdAt: Date(timeIntervalSince1970: 20))
        var item = MoongateCore.LibraryItem(title: "Video", versions: [first, second])

        XCTAssertEqual(item.phoneVersion?.id, first.id)
        let record = HostLibraryRecord(item: item, files: [oldVideo, oldSubtitles].map {
            HostArtifactFile(artifact: $0, url: root.appendingPathComponent($0.relativePath), root: root)
        })
        XCTAssertEqual(SnapshotMapper.playableFiles(record).map(\.file.artifact.id), [oldVideo.id])
        XCTAssertEqual(SnapshotMapper.subtitleTracks(item), [RemoteSubtitleTrack(originalLanguage: nil, targetLanguage: "zh-Hans")])
        // The progress is still the new version's.
        XCTAssertEqual(record.processing?.state, .transcribing)

        // Done: the new version takes over.
        second.processing = summary(.completed, .complete)
        item.versions = [first, second]
        XCTAssertEqual(item.phoneVersion?.id, second.id)

        // A first download has nothing finished to stand in.
        let only = MoongateCore.LibraryItem(title: "New", versions: [LibraryVersion(number: 1, processing: summary(.downloading, .download))])
        XCTAssertEqual(only.phoneVersion?.number, 1)
    }

    /// Recognition, translation and burning work on a whole video: it plays
    /// meanwhile. Only a download in progress offers nothing.
    func testAVideoPlaysWhileItsSubtitlesAreMadeButNotWhileItDownloads() throws {
        let video = try LibraryArtifact(role: .video, relativePath: "video.mp4", size: 10)
        for stage in [LibraryProcessingStage.transcribe, .translate, .burning, .transcode] {
            let working = record(item(state: .transcribing, stage: stage, progress: 0.4, artifacts: [video]))
            XCTAssertEqual(SnapshotMapper.playableFiles(working).map(\.file.artifact.id), [video.id], "\(stage)")
        }
        let downloading = record(item(state: .downloading, stage: .download, progress: 0.4, artifacts: [video]))
        XCTAssertEqual(SnapshotMapper.playableFiles(downloading), [])
        let recovering = record(item(state: .downloading, stage: .recovery, progress: 0.4, artifacts: [video]))
        XCTAssertEqual(SnapshotMapper.playableFiles(recovering), [])
    }

    func testTheLinkIsTheOneTheMacWouldCopy() throws {
        var video = item(state: .completed, artifacts: [])
        XCTAssertNil(SnapshotMapper.webPage(video), "Stored without ?v=, /watch no longer names the video")
        video.source = LibrarySourceDescriptor(urlString: "https://youtu.be/abc123?si=tracking")
        XCTAssertEqual(SnapshotMapper.webPage(video)?.absoluteString, "https://youtu.be/abc123")
        video.source = LibrarySourceDescriptor(urlString: "https://www.bilibili.com/video/BV1xx411c7mD")
        XCTAssertEqual(SnapshotMapper.webPage(video)?.absoluteString, "https://www.bilibili.com/video/BV1xx411c7mD")
        video.source = LibrarySourceDescriptor(urlString: "file:///Users/someone/Movies/clip.mkv")
        XCTAssertNil(SnapshotMapper.webPage(video), "A file on the Mac is never a link")
    }

    func testAFileThatCouldNotBeResolvedIsNotOffered() throws {
        let clean = try LibraryArtifact(role: .video, relativePath: "video.mp4")
        let unresolved = HostLibraryRecord(item: item(state: .completed, artifacts: [clean]), files: [])
        XCTAssertEqual(SnapshotMapper.playableFiles(unresolved), [])
    }

    func testTheSubtitleTrackSaysWhatItIsIn() throws {
        let document = try LibraryArtifact(role: .subtitleDocument, relativePath: "video.subtitles.json")
        let translated = SnapshotMapper.subtitleTracks(item(state: .completed, mode: "srtOnly", target: "zh-Hans", artifacts: [document]))
        XCTAssertEqual(translated, [RemoteSubtitleTrack(originalLanguage: nil, targetLanguage: "zh-Hans")])

        let original = SnapshotMapper.subtitleTracks(item(state: .completed, mode: "off", target: "zh-Hans", artifacts: [document]))
        XCTAssertEqual(original, [RemoteSubtitleTrack(originalLanguage: nil, targetLanguage: nil)])

        let video = try LibraryArtifact(role: .video, relativePath: "video.mp4")
        XCTAssertEqual(SnapshotMapper.subtitleTracks(item(state: .completed, artifacts: [video])), [])
    }

    func testTheRevisionIgnoresProgressButNotWhatThePhoneShows() throws {
        let id = UUID()
        let video = try LibraryArtifact(id: UUID(), role: .video, relativePath: "video.mp4", size: 10)
        let base = item(state: .downloading, stage: .download, progress: 0.1, artifacts: [video], id: id)
        let first = SnapshotMapper.revision([record(base)])

        let further = ProcessingSummary(state: .downloading, stage: .download, progress: 0.8)
        XCTAssertEqual(SnapshotMapper.revision([record(base, live: further)]), first, "Progress alone does not reload the library")

        let translating = ProcessingSummary(state: .translating, stage: .translate, progress: 0.1)
        XCTAssertNotEqual(SnapshotMapper.revision([record(base, live: translating)]), first)

        var renamed = base
        renamed.title = "Another title"
        XCTAssertNotEqual(SnapshotMapper.revision([record(renamed)]), first)

        let replaced = try LibraryArtifact(id: video.id, role: .video, relativePath: "video.mp4", size: 11)
        XCTAssertNotEqual(SnapshotMapper.revision([record(item(state: .downloading, stage: .download, progress: 0.1, artifacts: [replaced], id: id))]), first)

        // The revision reads records only: resolving files does not change it.
        XCTAssertEqual(SnapshotMapper.revision([HostLibraryRecord(item: base)]), first)
    }
}
