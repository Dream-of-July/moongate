import Foundation
import MoongateMobileCore
import XCTest
@testable import Moongate
@testable import MoongateCore

/// What the window says and does about a translation checked against a song's public
/// lyrics (参考公开歌词): the library record, translating again without them, the
/// inspector and queue lines, and the transcript's mark and "改回改字前".
@MainActor
final class LyricsReferenceAppTests: XCTestCase {
    private let localizer = Localizer(language: .zhHans)

    // MARK: The library record

    func testTheVersionRecordsWhereItsLyricsCameFromOrThatItDeclinedThem() {
        var used = makeItem()
        used.stage = .done
        used.lyricsReferenceSource = "lrclib:41"
        used.lyricsChangedCueCount = 3
        XCTAssertEqual(recorded(used).lyricsReference, "lrclib:41")
        XCTAssertTrue(recorded(used).usedLyricsReference)

        var declined = makeItem()
        declined.stage = .done
        declined.declinesLyricsReference = true
        XCTAssertEqual(recorded(declined).lyricsReference, LibraryProcessingConfiguration.lyricsReferenceOff)
        XCTAssertTrue(recorded(declined).declinesLyricsReference)

        // The setting being off is not a request: the next reprocess follows the setting.
        var plain = makeItem()
        plain.stage = .done
        plain.settings.lyricsReferenceEnabled = false
        XCTAssertNil(recorded(plain).lyricsReference)
    }

    func testAVersionWithoutLyricsIsWrittenAsBefore() throws {
        let configuration = LibraryProcessingConfiguration(subtitleMode: "srtOnly", targetLanguage: "zh-Hans")
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(configuration)) as? [String: Any]
        )
        XCTAssertNil(json["lyricsReference"])
    }

    func testTranslatingWithOrWithoutLyricsOnlyTranslatesAgain() {
        let previous = LibraryProcessingConfiguration(
            subtitleMode: ChineseSubtitleMode.burnIn.rawValue,
            subtitleSource: SubtitleSourceKind.localASR.rawValue,
            targetLanguage: "zh-Hans",
            lyricsReference: "lrclib:41"
        )
        let draft = LibraryWorkspaceModel.withoutLyricsDraft(previous)
        XCTAssertEqual(draft.lyricsReference, "off")
        XCTAssertTrue(draft.declinesLyricsReference)
        XCTAssertFalse(draft.usedLyricsReference)
        let changes = LibraryWorkspaceModel.changedFields(original: previous, draft: draft)
        XCTAssertEqual(changes, [.translationModel])
        let plan = ReprocessPlanner.plan(for: ReprocessRequest(
            sourceVersionID: UUID(), changedFields: changes, configuration: draft, previousConfiguration: previous
        ))
        XCTAssertEqual(plan.steps, [.translate, .burn], "Recognition is reused")
        XCTAssertTrue(LibraryWorkspaceModel.changedFields(original: previous, draft: previous).isEmpty)
    }

    func testADeclinedReprocessTurnsTheLookupOffForThatTaskOnly() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Moongate/ViewModel.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "func enqueueLibraryReprocess"))
        let body = source[start.lowerBound...]
        let call = try XCTUnwrap(body.range(of: "queue.enqueueReprocess("))
        let before = body[..<call.lowerBound]
        XCTAssertTrue(before.contains("let declinesLyricsReference = configuration.declinesLyricsReference"))
        XCTAssertTrue(before.contains("if declinesLyricsReference { taskSettings.lyricsReferenceEnabled = false }"))
        XCTAssertTrue(body[call.lowerBound...].prefix(1200).contains("declinesLyricsReference: declinesLyricsReference"))
    }

    // MARK: Inspector and queue

    func testTheSubtitleLineNamesTheLyricsOnlyWhenATranslationUsedThem() {
        let used = LibraryProcessingConfiguration(subtitleMode: "srtOnly", targetLanguage: "zh-Hans", lyricsReference: "lrclib:41")
        XCTAssertEqual(
            BrowseWording.subtitleOutcome(used, localizer: localizer),
            localizer.t(L.Library.subtitleOutcomeTranslatedFile) + " · 已匹配公开歌词"
        )
        for configuration in [
            LibraryProcessingConfiguration(subtitleMode: "srtOnly", targetLanguage: "zh-Hans"),
            LibraryProcessingConfiguration(subtitleMode: "srtOnly", targetLanguage: "zh-Hans", lyricsReference: "off"),
            LibraryProcessingConfiguration(subtitleMode: "off", lyricsReference: "lrclib:41"),
        ] {
            XCTAssertFalse(
                BrowseWording.subtitleOutcome(configuration, localizer: localizer)?
                    .contains(localizer.t(L.Lyrics.sourceLabel)) == true,
                String(describing: configuration.lyricsReference)
            )
        }
    }

    func testTheInspectorLineCountsChangedLinesAndWarnsOfAnotherVersion() {
        var reference = SubtitleDocument.LyricsReference(
            provider: "lrclib", id: 41, trackName: "Sky Band Song", artistName: "Sky Band",
            lyricsDurationSeconds: 200, mediaDurationSeconds: 202, versionMismatch: false,
            coveredCueRatio: 0.8, matchedCueCount: 12, changedCueCount: 3, algorithmVersion: 1
        )
        XCTAssertEqual(LyricsReferenceWording.inspectorLine(reference, localizer: localizer), "已匹配公开歌词 · 改了 3 句")
        reference.versionMismatch = true
        XCTAssertEqual(
            LyricsReferenceWording.inspectorLine(reference, localizer: localizer),
            "已匹配公开歌词 · 改了 3 句\n匹配到的歌词可能是另一个版本"
        )
        XCTAssertEqual(LyricsReferenceWording.inspectorLine(nil, localizer: localizer), "已匹配公开歌词")
        XCTAssertEqual(
            LyricsReferenceWording.inspectorLine(reference, localizer: Localizer(language: .en)),
            "Matched with public lyrics · lines changed: 3\nThe matched lyrics may be from a different version"
        )
    }

    func testTheQueueSaysSoOnlyWhenLyricsWereUsed() {
        var used = makeItem()
        used.stage = .done
        used.lyricsReferenceSource = "lrclib:41"
        used.lyricsChangedCueCount = 2
        XCTAssertEqual(LibraryWorkspaceModel.liveDetails(for: used).screenTextNote, CoreL10n.t(L.Lyrics.inspectorChanged, 2))

        var none = makeItem()
        none.stage = .done
        XCTAssertNil(LibraryWorkspaceModel.liveDetails(for: none).screenTextNote, "A lookup that found nothing says nothing")

        var running = makeItem()
        running.stage = .downloading
        running.statusText = CoreL10n.t(L.Lyrics.searching)
        XCTAssertEqual(LibraryWorkspaceModel.liveDetails(for: running).phaseStatus, CoreL10n.t(L.Lyrics.searching))
        running.isPaused = true
        XCTAssertNil(LibraryWorkspaceModel.liveDetails(for: running).phaseStatus)
    }

    // MARK: Transcript

    func testACorrectedLineIsMarkedAndRestoringItHidesBothMarks() throws {
        var document = SubtitleDocument(
            targetLanguage: "zh-Hans",
            style: .bilingual,
            cues: [
                SubtitleDocument.Cue(start: 1, end: 3, original: "星の歌を", translation: "星之歌", recognized: "ほしのうたお"),
                SubtitleDocument.Cue(start: 3, end: 5, original: "空へ", translation: "向天空"),
            ]
        )
        var rows = Transcript.rows(document, mode: .bilingual)
        XCTAssertTrue(rows[0].isFromLyrics)
        XCTAssertFalse(rows[0].isRevised)
        XCTAssertFalse(rows[1].isFromLyrics)

        // 改回改字前: the original goes back to the recognized text; the translation stays.
        let key = try XCTUnwrap(document.key(at: 0))
        let (restored, changed) = try SubtitleRevisionSave.apply(
            .edit(key, original: "ほしのうたお", translation: document.cues[0].shownTranslation),
            to: document,
            at: Date(timeIntervalSince1970: 10)
        )
        XCTAssertEqual(changed, [0])
        document = restored
        XCTAssertEqual(document.cues[0].shownOriginal, "ほしのうたお")
        XCTAssertEqual(document.cues[0].shownTranslation, "星之歌")
        rows = Transcript.rows(document, mode: .bilingual)
        XCTAssertFalse(rows[0].isFromLyrics)
        XCTAssertFalse(rows[0].isRevised, "Not shown as edited")
        XCTAssertTrue(rows[0].hasRevision, "还原 can still go back to the lyric text")

        // A translation edit on top of it is the person's own: shown as edited.
        let (edited, _) = try SubtitleRevisionSave.apply(
            .edit(key, original: "ほしのうたお", translation: "星星的歌"),
            to: document,
            at: Date(timeIntervalSince1970: 20)
        )
        let editedRows = Transcript.rows(edited, mode: .bilingual)
        XCTAssertTrue(editedRows[0].isRevised)
        XCTAssertFalse(editedRows[0].isFromLyrics)
    }

    // MARK: Strings

    func testEveryLyricsStringIsTranslated() {
        let keys = [
            L.Lyrics.settingToggle, L.Lyrics.settingFooter, L.Lyrics.sourceLabel, L.Lyrics.inspectorChanged,
            L.Lyrics.versionMayDiffer, L.Lyrics.retranslateWithout, L.Lyrics.transcriptMark,
            L.Lyrics.restorePreCorrection, L.Lyrics.searching,
        ]
        for language in [AppLanguage.zhHans, .zhHant, .en] {
            let table = Localizer(language: language)
            for key in keys {
                XCTAssertNotEqual(table.t(key), key, "\(language) \(key)")
                XCTAssertFalse(table.t(key).isEmpty)
            }
        }
        XCTAssertEqual(Localizer(language: .zhHant).t(L.Lyrics.inspectorChanged, 2), "已比對公開歌詞 · 改了 2 句")
        // Says only what is sent and what is not.
        let footer = localizer.t(L.Lyrics.settingFooter)
        XCTAssertTrue(footer.contains("歌名和频道名"))
        XCTAssertTrue(footer.contains("不上传声音"))
    }

    func testTheDiagnosticsReportCarriesOnlyWhetherTheLookupIsOn() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Moongate/DiagnosticsExport.swift"), encoding: .utf8)
        let lines = source.components(separatedBy: .newlines).filter { $0.localizedCaseInsensitiveContains("lyrics") }
        XCTAssertEqual(lines.filter { $0.contains("\"Lyrics reference: ") }.count, 1)
        XCTAssertTrue(lines.allSatisfy { !$0.contains("lyricsReferenceSource") && !$0.contains("lyrics-cache") })
    }

    // MARK: - Helpers

    private func recorded(_ item: QueueManager.QueueItem) -> LibraryProcessingConfiguration {
        LibraryWorkspaceModel.recordedProcessing(for: item, at: Date(timeIntervalSince1970: 100)).configuration
    }

    private func makeItem() -> QueueManager.QueueItem {
        QueueManager.QueueItem(
            id: UUID(),
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            title: "Sky Band Song",
            thumbnailURL: nil,
            info: VideoInfo(
                sourceURL: "https://example.com/v", videoID: "v", title: "Sky Band Song",
                durationText: nil, thumbnailURL: nil, uploader: nil, formats: [], subtitles: []
            ),
            request: DownloadRequest(
                url: "https://example.com/v", videoID: "v", formatID: "best",
                subtitleLangs: [], autoSubtitleLangs: [],
                destinationDirectory: FileManager.default.temporaryDirectory
            ),
            chineseMode: .srtOnly,
            settings: AppSettings(),
            stage: .queued,
            progressPlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: true, shouldBurn: false),
            workPlan: TaskWorkPlan(queuePlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: true, shouldBurn: false)),
            resultFiles: [],
            isPaused: false,
            control: TaskControlToken(),
            skipDownloadWhenStarted: false
        )
    }
}
