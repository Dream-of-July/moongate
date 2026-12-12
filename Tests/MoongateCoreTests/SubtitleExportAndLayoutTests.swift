import XCTest
@testable import MoongateCore

final class SubtitleExportTests: XCTestCase {
    private let document = SubtitleDocument(targetLanguage: "zh-Hans", style: .bilingual, cues: [
        .init(start: 1, end: 3.5, original: "Welcome <back> & hi", translation: "欢迎回来"),
        .init(start: 4, end: 6.2, original: "It runs on a single battery,\nand it can walk.", translation: "它只用一节电池，\n还能走路"),
        .init(start: 3723.004, end: 3724, original: "Kept original"),
    ])

    func testSRTForEachContent() {
        XCTAssertEqual(SubtitleExport.srt(document, content: .original), """
        1
        00:00:01,000 --> 00:00:03,500
        Welcome <back> & hi

        2
        00:00:04,000 --> 00:00:06,200
        It runs on a single battery,
        and it can walk.

        3
        01:02:03,004 --> 01:02:04,000
        Kept original

        """)
        XCTAssertEqual(SubtitleExport.srt(document, content: .translation), """
        1
        00:00:01,000 --> 00:00:03,500
        欢迎回来

        2
        00:00:04,000 --> 00:00:06,200
        它只用一节电池，
        还能走路

        3
        01:02:03,004 --> 01:02:04,000
        Kept original

        """)
        XCTAssertTrue(SubtitleExport.srt(document, content: .bilingual).hasPrefix("1\n00:00:01,000 --> 00:00:03,500\n欢迎回来\nWelcome <back> & hi\n\n"),
                      "bilingual puts the translation on top, as burned")
    }

    func testVTTEscapesMarkupAndUsesDots() {
        let vtt = SubtitleExport.vtt(document, content: .bilingual)
        XCTAssertTrue(vtt.hasPrefix("WEBVTT\n\n00:00:01.000 --> 00:00:03.500\n欢迎回来\nWelcome &lt;back&gt; &amp; hi\n\n"))
        XCTAssertTrue(vtt.hasSuffix("01:02:03.004 --> 01:02:04.000\nKept original\n"))
        // Our own VTT reads back through the engine parser.
        let reread = SubtitleFormats.parseVTT(SubtitleExport.vtt(document, content: .original))
        XCTAssertEqual(reread.count, 3)
        XCTAssertEqual(SubtitleFormats.seconds(fromSRTTime: reread[2].start) ?? 0, 3723.004, accuracy: 0.001)
    }

    func testTXTJoinsLinesForReading() {
        XCTAssertEqual(SubtitleExport.txt(document, content: .original),
                       "Welcome <back> & hi\nIt runs on a single battery, and it can walk.\nKept original\n")
        XCTAssertEqual(SubtitleExport.txt(document, content: .translation),
                       "欢迎回来\n它只用一节电池，还能走路\nKept original\n")
        XCTAssertEqual(SubtitleExport.txt(document, content: .bilingual),
                       "欢迎回来\nWelcome <back> & hi\n\n它只用一节电池，还能走路\nIt runs on a single battery, and it can walk.\n\nKept original\n")
    }

    func testEmptyDocumentExportsNothingButAValidVTTHeader() {
        let empty = SubtitleDocument(targetLanguage: nil, style: .originalOnly, cues: [])
        XCTAssertEqual(SubtitleExport.srt(empty, content: .original), "")
        XCTAssertEqual(SubtitleExport.txt(empty, content: .bilingual), "")
        XCTAssertEqual(SubtitleExport.vtt(empty, content: .original), "WEBVTT\n\n")
        XCTAssertEqual(SubtitleExport.Format.allCases.map(\.fileExtension), ["srt", "vtt", "txt"])
    }

    func testPublicWrappersMatchEngineParsers() {
        let raw = "\u{FEFF}1\r\n00:00:01,000 --> 00:00:02,000\r\nHello\r\n"
        XCTAssertEqual(SubtitleFormats.parseSRT(raw).map(\.text), parseSRT(raw).map(\.text))
        XCTAssertEqual(SubtitleFormats.serializeSRT(parseSRT(raw)), serializeSRT(parseSRT(raw)))
        XCTAssertEqual(SubtitleFormats.parse(raw, fileName: "a.srt").count, 1)
        XCTAssertEqual(SubtitleFormats.srtTime(fromSeconds: 61.5), "00:01:01,500")
        XCTAssertNil(SubtitleFormats.seconds(fromSRTTime: "nope"))
    }
}

final class SubtitleLayoutTests: XCTestCase {
    func testBilingualLinesMatchBurnedSizesAndOpacity() {
        let layout = SubtitleLayout(videoWidth: 1920, videoHeight: 1080, alignment: SubtitleLayout.topAlignment, primaryColorBGRHex: "00FFFF")
        XCTAssertEqual(layout, SubtitleLayout(aspect: 16.0 / 9.0, alignment: 8, primaryColorBGRHex: "00FFFF"))
        let lines = layout.lines(translation: "你好，世界", original: "Hello, world")
        XCTAssertEqual(lines.map(\.role), [.translation, .original])
        XCTAssertEqual(lines[0].size, 13)
        XCTAssertEqual(lines[1].size, 10)
        XCTAssertEqual(lines[0].fontName, SubtitleLayout.fontName)
        XCTAssertEqual(lines[0].fillOpacity, 1 - 10.0 / 255, accuracy: 0.0001)
        XCTAssertEqual(lines[0].outlineOpacity, 1)
        XCTAssertEqual(lines[1].fillOpacity, 0.8, accuracy: 0.001)
        XCTAssertEqual(lines[1].outlineOpacity, 0.8, accuracy: 0.001)
        XCTAssertEqual(layout.alignment, 8)
        XCTAssertEqual(layout.marginV, 20)
        XCTAssertEqual(layout.marginH, 13)
    }

    func testSingleLanguageLines() {
        let layout = SubtitleLayout(aspect: 16.0 / 9.0)
        let original = layout.lines(translation: nil, original: "Only the original")
        XCTAssertEqual(original.map(\.role), [.original])
        XCTAssertEqual(original[0].size, layout.originalSize, "an original alone keeps the smaller burned size")
        XCTAssertEqual(original[0].outlineOpacity, 1)
        let translation = layout.lines(translation: "只有译文", original: "")
        XCTAssertEqual(translation.map(\.role), [.translation])
        XCTAssertEqual(layout.lines(translation: "  ", original: nil), [])
    }

    func testPortraitAndScaleFollowTheBurner() {
        let portrait = SubtitleLayout(videoWidth: 1080, videoHeight: 1920, fontScale: 1.4)
        XCTAssertEqual(portrait.chineseSize, FFmpegBurner.ASSLayout(aspect: 9.0 / 16.0, fontScale: 1.4).chineseSize)
        XCTAssertEqual(SubtitleLayout(videoWidth: nil, videoHeight: 0), SubtitleLayout(aspect: 16.0 / 9.0))
    }

    func testLongLinesWrapLikeTheBurnedCue() {
        let layout = SubtitleLayout(aspect: 9.0 / 16.0)
        let translation = "这是一个非常非常长的中文译文句子，用来测试在不同画面比例下的自动换行是否保持不变，以及标点处的切分。"
        let original = "This is a very long English original sentence that should wrap across multiple lines when the frame is narrow enough."
        let explicit = layout.lines(translation: translation, original: original)
        let burned = layout.burnedLines([translation, original])
        XCTAssertEqual(explicit, burned)
        XCTAssertGreaterThan(explicit.filter { $0.role == .translation }.count, 1)
        XCTAssertGreaterThan(explicit.filter { $0.role == .original }.count, 1)
    }

    func testLatinTranslationWrapsByWord() {
        let layout = SubtitleLayout(aspect: 9.0 / 16.0)
        let lines = layout.lines(translation: "This translation into English is long enough to need more than one line here", original: nil)
        XCTAssertGreaterThan(lines.count, 1)
        XCTAssertTrue(lines.allSatisfy { !$0.text.hasPrefix(" ") && !$0.text.hasSuffix(" ") })
        XCTAssertEqual(lines.map(\.text).joined(separator: " "), "This translation into English is long enough to need more than one line here")
    }

    func testScriptUnitsScaleWithThePicture() {
        let layout = SubtitleLayout(aspect: 16.0 / 9.0)
        XCTAssertEqual(layout.points(13, renderedHeight: 576), 26, accuracy: 0.0001)
        XCTAssertEqual(layout.points(13, renderedHeight: 0), 0)
        XCTAssertTrue(SubtitleLayout.isSimplifiedChineseLine("我会一直在你身边"))
        XCTAssertFalse(SubtitleLayout.isSimplifiedChineseLine("ずっとそばにいるよ"))
    }
}

final class PlaybackVideoChoiceTests: XCTestCase {
    private func version(mode: String?, _ artifacts: [LibraryArtifact]) -> LibraryVersion {
        LibraryVersion(
            number: 1,
            processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1, configuration: .init(subtitleMode: mode)),
            artifacts: artifacts
        )
    }

    func testBurnedVersionPlaysTheCleanOriginal() throws {
        let rendered = try LibraryArtifact(role: .renderedVideo, relativePath: "Movie (subtitled).mp4")
        let clean = try LibraryArtifact(role: .video, relativePath: "Movie.mp4")
        let choice = ReprocessWorkspace.playbackVideo(from: version(mode: "burnIn", [rendered, clean]))
        XCTAssertEqual(choice, PlaybackVideoChoice(artifact: clean, hasBurnedSubtitles: false))
    }

    func testLegacyRecordWithTwoPlainVideosUsesTheTrailingCleanOne() throws {
        let burned = try LibraryArtifact(role: .video, relativePath: "Movie.zh.mp4")
        let clean = try LibraryArtifact(role: .video, relativePath: "Movie.mp4")
        let choice = ReprocessWorkspace.playbackVideo(from: version(mode: "burnOriginal", [burned, clean]))
        XCTAssertEqual(choice?.artifact, clean)
        XCTAssertEqual(choice?.hasBurnedSubtitles, false)
    }

    func testMissingCleanVideoFallsBackToBurnedAndSaysSo() throws {
        let rendered = try LibraryArtifact(role: .renderedVideo, relativePath: "Movie (subtitled).mp4")
        let clean = try LibraryArtifact(role: .video, relativePath: "Movie.mp4")
        let onlyRendered = ReprocessWorkspace.playbackVideo(from: version(mode: "burnIn", [rendered]))
        XCTAssertEqual(onlyRendered, PlaybackVideoChoice(artifact: rendered, hasBurnedSubtitles: true))

        let cleanGone = ReprocessWorkspace.playbackVideo(from: version(mode: "burnIn", [rendered, clean])) { $0.id != clean.id }
        XCTAssertEqual(cleanGone, PlaybackVideoChoice(artifact: rendered, hasBurnedSubtitles: true))

        let nothingOnDisk = ReprocessWorkspace.playbackVideo(from: version(mode: "burnIn", [rendered, clean])) { _ in false }
        XCTAssertEqual(nothingOnDisk?.artifact, clean, "with nothing on disk the clean file is still the one reported missing")
    }

    func testCandidatesListCleanFirstThenBurnedForFallback() throws {
        let rendered = try LibraryArtifact(role: .renderedVideo, relativePath: "Movie (subtitled).mp4")
        let clean = try LibraryArtifact(role: .video, relativePath: "Movie.webm")
        let subtitle = try LibraryArtifact(role: .translatedSubtitle, relativePath: "Movie.en.zh-Hans.srt")
        XCTAssertEqual(ReprocessWorkspace.playbackVideoCandidates(from: version(mode: "burnIn", [rendered, subtitle, clean])), [
            PlaybackVideoChoice(artifact: clean, hasBurnedSubtitles: false),
            PlaybackVideoChoice(artifact: rendered, hasBurnedSubtitles: true),
        ])
    }

    func testSoftSubtitleVersionPlaysItsOnlyVideo() throws {
        let video = try LibraryArtifact(role: .video, relativePath: "Clip.mp4")
        let subtitle = try LibraryArtifact(role: .translatedSubtitle, relativePath: "Clip.en.zh-Hans.srt")
        XCTAssertEqual(
            ReprocessWorkspace.playbackVideo(from: version(mode: "srtOnly", [subtitle, video])),
            PlaybackVideoChoice(artifact: video, hasBurnedSubtitles: false)
        )
        XCTAssertNil(ReprocessWorkspace.playbackVideo(from: version(mode: "srtOnly", [subtitle])))
    }
}
