import Foundation
import XCTest
@testable import Moongate
@testable import MoongateCore
@testable import MoongateMobileCore

/// The inspector's file rows: two files of the same kind get a short word
/// that tells them apart; a file alone of its kind keeps the plain title.
@MainActor
final class LibraryFileQualifierTests: XCTestCase {
    private typealias File = LibraryFileList.File

    private func file(_ role: LibraryArtifactRole, _ name: String) -> File {
        File(id: UUID(), role: role, name: name, size: 1, removal: nil)
    }

    func testPlatformAndLocalRecognitionSubtitlesAreToldApartByWhereTheyCameFrom() {
        let files = [
            file(.video, "Song.mp4"),
            file(.sourceSubtitle, "Song.mn-orig.vtt"),
            file(.sourceSubtitle, "Song.local-asr.mn.srt"),
            file(.translatedSubtitle, "Song.local-asr.mn.zh-Hans.srt"),
        ].distinguished()

        XCTAssertEqual(files.map(\.qualifier), [[], [.platform], [.localRecognition], []],
                       "Only the two original-subtitle rows share a title")
    }

    func testEveryProvenanceTheirNamesCarry() {
        XCTAssertEqual(LibraryFileList.provenance(ofSubtitleNamed: "Talk.en.vtt"), .platform)
        XCTAssertEqual(LibraryFileList.provenance(ofSubtitleNamed: "Talk.LOCAL-ASR.en.srt"), .localRecognition)
        XCTAssertEqual(LibraryFileList.provenance(ofSubtitleNamed: "Talk.cloud-asr.en.srt"), .cloudRecognition)
        XCTAssertEqual(LibraryFileList.provenance(ofSubtitleNamed: "imported-subtitle.en.srt"), .imported)
    }

    func testTheFileTypeIsUsedWhenTheSourceDoesNotTellThemApart() {
        let platform = [file(.sourceSubtitle, "Talk.en.vtt"), file(.sourceSubtitle, "Talk.en.srt")]
        XCTAssertEqual(LibraryFileList.qualifiers(forSameTitled: platform), [[.fileType("VTT")], [.fileType("SRT")]])

        let videos = [file(.video, "Talk.mp4"), file(.video, "Talk.webm")]
        XCTAssertEqual(videos.distinguished().map(\.qualifier), [[.fileType("MP4")], [.fileType("WEBM")]],
                       "Where a file came from is only said for subtitles")
    }

    func testBothAreUsedWhenNeitherAloneTellsThemApart() {
        let files = [
            file(.sourceSubtitle, "Talk.en.vtt"),
            file(.sourceSubtitle, "Talk.en.srt"),
            file(.sourceSubtitle, "Talk.local-asr.en.srt"),
        ]
        XCTAssertEqual(LibraryFileList.qualifiers(forSameTitled: files), [
            [.platform, .fileType("VTT")],
            [.platform, .fileType("SRT")],
            [.localRecognition, .fileType("SRT")],
        ])
    }

    func testNoWordIsAddedWhenNothingTellsThemApart() {
        let files = [file(.translatedSubtitle, "Talk.en.zh-Hans.srt"), file(.translatedSubtitle, "Talk.ja.zh-Hans.srt")]
        XCTAssertEqual(files.distinguished().map(\.qualifier), [[], []])
        XCTAssertEqual(LibraryFileList.qualifiers(forSameTitled: [file(.sourceSubtitle, "Talk.en.vtt")]), [[]])
    }

    func testAThumbnailSharesTheOtherFileTitle() {
        let files = [file(.thumbnail, "Talk.jpg"), file(.other, "Talk.info.json")].distinguished()
        XCTAssertEqual(files.map(\.qualifier), [[.fileType("JPG")], [.fileType("JSON")]])
    }

    func testTheFileListQualifiesTheRowsOfEachVersion() throws {
        let item = MoongateCore.LibraryItem(
            title: "Song",
            versions: [
                LibraryVersion(number: 1, processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1),
                               artifacts: [
                                   try LibraryArtifact(role: .video, relativePath: "Song/Song.mp4", size: 100),
                                   try LibraryArtifact(role: .sourceSubtitle, relativePath: "Song/Song.mn-orig.vtt", size: 2_000),
                                   try LibraryArtifact(role: .sourceSubtitle, relativePath: "Song/Song.local-asr.mn.srt", size: 86),
                               ]),
            ]
        )
        let list = LibraryFileList.make(item: item, isBusy: false, exists: { _ in true }) { $0.size }
        XCTAssertEqual(list.versions.first?.files.map(\.qualifier), [[], [.platform], [.localRecognition]])
    }

    func testTheRowTitleJoinsTheKindAndTheQualifier() {
        let localizer = Localizer(language: .zhHans)
        var subtitle = file(.sourceSubtitle, "Song.local-asr.mn.srt")
        XCTAssertEqual(LibraryDisplay.artifactLabel(subtitle, localizer: localizer), "原文字幕文件")
        subtitle.qualifier = [.localRecognition]
        XCTAssertEqual(LibraryDisplay.artifactLabel(subtitle, localizer: localizer), "原文字幕文件 · 本机识别")
        subtitle.qualifier = [.platform, .fileType("VTT")]
        XCTAssertEqual(LibraryDisplay.artifactLabel(subtitle, localizer: localizer), "原文字幕文件 · 视频自带 · VTT")
    }
}
