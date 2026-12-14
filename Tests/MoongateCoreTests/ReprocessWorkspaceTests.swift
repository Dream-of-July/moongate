import XCTest
@testable import MoongateCore

final class ReprocessWorkspaceTests: XCTestCase {
    func testIsolatedArtifactsNeverOverwritePriorVersionSubtitle() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoongateReprocessWorkspaceTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceDirectory = root.appendingPathComponent("v1", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        let video = sourceDirectory.appendingPathComponent("Movie.mp4")
        let subtitle = sourceDirectory.appendingPathComponent("Movie.zh-Hans.srt")
        try Data("video-v1".utf8).write(to: video)
        try Data("subtitle-v1".utf8).write(to: subtitle)

        let versionDirectory = try ReprocessWorkspace.createVersionDirectory(
            beside: sourceDirectory,
            versionNumber: 2
        )
        let copied = try ReprocessWorkspace.copyArtifacts([video, subtitle], to: versionDirectory)
        let copiedSubtitle = try XCTUnwrap(copied.first { $0.pathExtension == "srt" })

        try Data("subtitle-v2".utf8).write(to: copiedSubtitle)

        XCTAssertNotEqual(copiedSubtitle.deletingLastPathComponent(), subtitle.deletingLastPathComponent())
        XCTAssertEqual(try String(contentsOf: subtitle), "subtitle-v1")
        XCTAssertEqual(try String(contentsOf: copiedSubtitle), "subtitle-v2")
    }

    func testBurnReprocessCopiesCleanVideoInsteadOfRenderedVideo() throws {
        let rendered = try LibraryArtifact(role: .renderedVideo, relativePath: "v1/Movie (subtitled).mp4")
        let source = try LibraryArtifact(role: .video, relativePath: "v1/Movie.mp4")
        let subtitle = try LibraryArtifact(role: .translatedSubtitle, relativePath: "v1/Movie.zh-Hans.srt")
        let version = LibraryVersion(
            number: 1,
            processing: ProcessingSummary(
                state: .completed,
                stage: .complete,
                progress: 1,
                configuration: .init(subtitleMode: "burnIn")
            ),
            artifacts: [rendered, source, subtitle]
        )

        let copied = ReprocessWorkspace.localReprocessArtifacts(
            from: version,
            requiresCleanVideo: true
        )

        XCTAssertEqual(copied.first?.relativePath, source.relativePath)
        XCTAssertFalse(copied.contains { $0.id == rendered.id })
        XCTAssertTrue(copied.contains { $0.id == subtitle.id })
    }

    /// Recognizing again with another model: the earlier recognition's subtitles, their
    /// translation and subtitle document stay behind; the video, on-screen text and a
    /// subtitle that was not recognized come along.
    func testRecognizingAgainLeavesTheEarlierRecognizedSubtitlesBehind() throws {
        let video = try LibraryArtifact(role: .video, relativePath: "v1/Movie.mp4")
        let localSource = try LibraryArtifact(role: .sourceSubtitle, relativePath: "v1/Movie.local-asr.ja.srt")
        let localTranslation = try LibraryArtifact(role: .translatedSubtitle, relativePath: "v1/Movie.local-asr.ja.zh-Hans.srt")
        let document = try LibraryArtifact(role: .subtitleDocument, relativePath: "v1/Movie.local-asr.ja.zh-Hans.subtitles.json")
        let cloudSource = try LibraryArtifact(role: .sourceSubtitle, relativePath: "v1/Movie.cloud-asr.ja.srt")
        let screen = try LibraryArtifact(role: .screenText, relativePath: "v1/Movie.local-asr.ja.zh-Hans.screen.json")
        let platform = try LibraryArtifact(role: .sourceSubtitle, relativePath: "v1/Movie.ja.srt")
        let thumbnail = try LibraryArtifact(role: .thumbnail, relativePath: "v1/Movie.jpg")
        let version = LibraryVersion(
            number: 1,
            processing: ProcessingSummary(
                state: .completed, stage: .complete, progress: 1,
                configuration: .init(subtitleMode: "srtOnly", subtitleSource: "localASR")
            ),
            artifacts: [video, localSource, localTranslation, document, cloudSource, screen, platform, thumbnail]
        )

        let again = ReprocessWorkspace.localReprocessArtifacts(
            from: version, requiresCleanVideo: false, dropsRecognizedSubtitles: true
        ).map(\.relativePath)
        XCTAssertEqual(again, [video, screen, platform, thumbnail].map(\.relativePath))

        // Without recognizing again (a new style, a new translation) everything comes along.
        let reuse = ReprocessWorkspace.localReprocessArtifacts(from: version, requiresCleanVideo: false)
            .map(\.relativePath)
        XCTAssertEqual(Set(reuse), Set(version.artifacts.map(\.relativePath)))
    }

    func testOnlySpeechRecognitionOutputsCountAsRecognized() throws {
        let recognized: [(LibraryArtifactRole, String)] = [
            (.sourceSubtitle, "A/Talk.local-asr.en.srt"),
            (.sourceSubtitle, "A/Talk.CLOUD-ASR.en.vtt"),
            (.translatedSubtitle, "A/Talk.local-asr.en.zh-Hans.srt"),
            (.subtitleDocument, "A/Talk.cloud-asr.en.zh-Hans.subtitles.json"),
        ]
        for (role, path) in recognized {
            XCTAssertTrue(ReprocessWorkspace.isRecognitionOutput(try LibraryArtifact(role: role, relativePath: path)), path)
        }
        let kept: [(LibraryArtifactRole, String)] = [
            (.screenText, "A/Talk.local-asr.en.zh-Hans.screen.json"),
            (.sourceSubtitle, "A/Talk.en.srt"),
            (.translatedSubtitle, "A/Talk.en.zh-Hans.srt"),
            (.sourceSubtitle, "A/imported-subtitle.en.srt"),
            // A folder named like a recognized file does not make its files recognized.
            (.sourceSubtitle, "A.local-asr.x/Talk.en.srt"),
            (.video, "A/Talk.local-asr.en.mp4"),
        ]
        for (role, path) in kept {
            XCTAssertFalse(ReprocessWorkspace.isRecognitionOutput(try LibraryArtifact(role: role, relativePath: path)), path)
        }
    }
}
