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
