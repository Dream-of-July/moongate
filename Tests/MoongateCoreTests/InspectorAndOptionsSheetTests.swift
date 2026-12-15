import Foundation
@testable import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

/// U5: the inspector's rows, the options sheet's three-way subtitle choice, the
/// backup and recovery sheets and the export panel's rows (spec 2.9–2.11, 2.28).
@MainActor
final class InspectorAndOptionsSheetTests: XCTestCase {
    private let localizer = Localizer(language: .zhHans)

    // MARK: Inspector status

    private func card(
        complete: Bool = false,
        failure: Moongate.Failure? = nil,
        note: String? = nil,
        status: String = "正在下载"
    ) -> ItemCard {
        ItemCard(
            id: UUID(), title: "video", coverURL: nil,
            status: LibraryStatusLine(
                text: status, symbol: complete ? "" : "arrow.down.circle",
                tone: failure == nil ? .normal : .warning, isComplete: complete
            ),
            activity: nil, failure: failure, isPinned: false, site: "youtube.com", addedAt: Date(),
            note: note
        )
    }

    func testAFinishedVideoHasNoStatusRowUnlessItHasSomethingToSay() {
        XCTAssertEqual(InspectorStatusRow.make(card: card(complete: true), action: .play, asksForSubtitleChoice: false), .hidden)
        XCTAssertEqual(
            InspectorStatusRow.make(card: card(complete: true, note: "画面翻译没完成"), action: .play, asksForSubtitleChoice: false),
            .note("画面翻译没完成")
        )
    }

    func testAVideoThatNeedsThePersonSaysWhyWithOneFix() {
        let failed = card(failure: Moongate.Failure(kind: .network, message: "网络连不上", action: .retry), status: "处理失败")
        guard case .problem(_, let message, let fix) = InspectorStatusRow.make(
            card: failed, action: .retry, asksForSubtitleChoice: false
        ) else { return XCTFail("A failure is a problem row") }
        XCTAssertEqual(message, "网络连不上")
        XCTAssertEqual(fix, LibraryWorkspaceModel.ItemAction.retry)

        // Playing or showing the file is not a fix, so no button.
        for notAFix in [LibraryWorkspaceModel.ItemAction.play, .revealInFinder, .pause, .resume] {
            guard case .problem(_, _, let fix) = InspectorStatusRow.make(
                card: failed, action: notAFix, asksForSubtitleChoice: false
            ) else { return XCTFail("\(notAFix)") }
            XCTAssertNil(fix, "\(notAFix)")
        }
        guard case .problem(_, _, let paid) = InspectorStatusRow.make(
            card: failed, action: .continuePaid(.translation), asksForSubtitleChoice: false
        ) else { return XCTFail("A paid step waits") }
        XCTAssertEqual(paid, LibraryWorkspaceModel.ItemAction.continuePaid(.translation))
    }

    func testARunningVideoSaysWhereItStandsAndTheSubtitleQuestionSpeaksForItself() {
        guard case .progress(_, let text) = InspectorStatusRow.make(
            card: card(), action: .pause, asksForSubtitleChoice: false
        ) else { return XCTFail("A running task shows its line") }
        XCTAssertEqual(text, "正在下载")
        XCTAssertEqual(InspectorStatusRow.make(card: card(), action: nil, asksForSubtitleChoice: true), .hidden)
    }

    // MARK: Inspector files

    func testOnlyFilesAPersonCanUseAreListedButAllCountInTheTotal() throws {
        let listed: Set<LibraryArtifactRole> = [.video, .renderedVideo, .export, .sourceSubtitle, .translatedSubtitle]
        let roles: [LibraryArtifactRole] = [
            .video, .renderedVideo, .export, .sourceSubtitle, .translatedSubtitle,
            .subtitleDocument, .screenText, .thumbnail, .other,
        ]
        let version = LibraryVersion(
            number: 1,
            processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1),
            artifacts: try roles.map { try LibraryArtifact(role: $0, relativePath: "v/\($0.rawValue).bin", size: 10) }
        )
        let item = MoongateCore.LibraryItem(title: "video", versions: [version])
        let list = LibraryFileList.make(item: item, isBusy: false, exists: { _ in true }) { $0.size }
        let files = try XCTUnwrap(list.versions.first?.files)
        XCTAssertEqual(Set(files.filter(\.isListedInInspector).map(\.role)), listed)
        XCTAssertEqual(list.versions.first?.totalSize, Int64(roles.count * 10), "Internal files still count")
    }

    func testTheInspectorIsHeadedByTheTitleAndLeavesOutWhatHasNoUse() throws {
        let inspector = try source("LibraryInspector.swift")
        XCTAssertTrue(inspector.contains("Text(item.title)\n                .lineLimit(2)"), "第一组用视频标题")
        for gone in [
            "L.Library.fileInformation", "L.Library.fieldFormat", "L.Library.unknown",
            "L.Library.artifactPending", "L.Library.add)", "L.Library.moveToTrashEllipsis",
            "removalSection", "spacing: 6", "minLength: 8",
        ] {
            XCTAssertFalse(inspector.contains(gone), "检查器不再有 \(gone)")
        }
        let tags = try XCTUnwrap(slice(inspector, from: "private var tagsSection", to: "private func addTag"))
        XCTAssertTrue(tags.contains("Toggle(localizer.t(L.Library.pinVideo)"), "置顶开关在标签组第一行")
        XCTAssertTrue(tags.contains(".onSubmit { addTag() }"), "回车添加标签")
        // The video's own subtitle and the AI fallback share the subtitle row.
        let subtitle = try XCTUnwrap(slice(inspector, from: "private var subtitleRow", to: "/// The model that made"))
        XCTAssertTrue(subtitle.contains("L.PlatformSubtitles.retranslateWithAI"))
        XCTAssertFalse(inspector.contains("L.PlatformSubtitles.sourceLabel"), "没有单独的自带字幕行")

        let shell = try source("Shell/BrowseShell.swift")
        XCTAssertTrue(shell.contains("L.Library.inspectorSelectedVideos, browse.selection.count"))
        XCTAssertTrue(shell.contains("systemImage: \"square.stack\""))
    }

    func testTheSubtitleRowDoesNotRepeatTheLyricsRow() {
        let used = LibraryProcessingConfiguration(subtitleMode: "srtOnly", targetLanguage: "zh-Hans", lyricsReference: "lrclib:41")
        XCTAssertEqual(
            BrowseWording.subtitleOutcome(used, namesLyrics: false, localizer: localizer),
            localizer.t(L.Library.subtitleOutcomeTranslatedFile)
        )
    }

    func testMultipleSelectionIsNamedInEveryLanguage() {
        XCTAssertEqual(localizer.t(L.Library.inspectorSelectedVideos, 3), "已选 3 个视频")
        XCTAssertEqual(Localizer(language: .en).t(L.Library.inspectorSelectedVideos, 3), "3 Videos Selected")
        XCTAssertEqual(Localizer(language: .zhHant).t(L.Library.inspectorSelectedVideos, 3), "已選取 3 支影片")
    }

    // MARK: Options sheet

    func testSavedOptionsReadAsThePopoversChoices() {
        func read(_ mode: ChineseSubtitleMode, source: String? = nil, language: String? = nil) -> ProcessingSubtitleChoice {
            ProcessingSubtitleChoice(
                reading: LibraryProcessingConfiguration(
                    subtitleMode: mode.rawValue, subtitleSource: source, targetLanguage: language
                ),
                defaultLanguage: "zh-Hans"
            )
        }
        XCTAssertEqual(read(.off), ProcessingSubtitleChoice(choice: .videoOnly, language: "zh-Hans"))
        XCTAssertEqual(read(.off, source: "manual"), ProcessingSubtitleChoice(choice: .subtitleFile, language: nil),
                       "原文字幕文件现在选得到")
        XCTAssertEqual(read(.srtOnly, language: "ja"), ProcessingSubtitleChoice(choice: .subtitleFile, language: "ja"))
        XCTAssertEqual(read(.burnOriginal), ProcessingSubtitleChoice(choice: .burnIn, language: nil))
        XCTAssertEqual(read(.burnIn), ProcessingSubtitleChoice(choice: .burnIn, language: "zh-Hans"))
    }

    func testEveryChoiceGoesThroughTheAddChoiceMapping() {
        for choice in AddChoice.allCases {
            for language in [nil, "zh-Hans"] as [String?] {
                let picked = ProcessingSubtitleChoice(choice: choice, language: language)
                XCTAssertEqual(picked.outcome, choice.subtitleOutcome(translatingTo: language))
                XCTAssertEqual(picked.keepsSourceSubtitle, choice.keepsSourceSubtitle(translatingTo: language))
            }
        }
    }

    func testGoingBackToTheOriginalChoiceChangesNothing() {
        let original = LibraryProcessingConfiguration(subtitleMode: "srtOnly", subtitleSource: "manual", quality: "best")
        var draft = original
        draft = ProcessingSubtitleChoice(choice: .burnIn, language: "ja")
            .applied(to: draft, original: original, defaultLanguage: "zh-Hans")
        XCTAssertEqual(draft.subtitleMode, "burnIn")
        XCTAssertEqual(draft.targetLanguage, "ja")
        draft = ProcessingSubtitleChoice(choice: .subtitleFile, language: "zh-Hans")
            .applied(to: draft, original: original, defaultLanguage: "zh-Hans")
        XCTAssertEqual(draft, original, "The default language is written back as it was: no spurious translation")
    }

    func testAnUntranslatedSubtitleFileIsOfferedOnlyWhereItCanRun() {
        let translated = LibraryProcessingConfiguration(subtitleMode: "srtOnly", subtitleSource: "manual")
        let originalFile = LibraryProcessingConfiguration(subtitleMode: "off", subtitleSource: "manual")
        let videoOnly = LibraryProcessingConfiguration(subtitleMode: "off")
        XCTAssertTrue(ProcessingSubtitleChoice.offersUntranslatedFile(isQueued: true, original: translated))
        XCTAssertFalse(ProcessingSubtitleChoice.offersUntranslatedFile(isQueued: true, original: videoOnly))
        XCTAssertFalse(ProcessingSubtitleChoice.offersUntranslatedFile(isQueued: false, original: translated),
                       "A new pass only recognizes for a translation or a burn")
        XCTAssertTrue(ProcessingSubtitleChoice.offersUntranslatedFile(isQueued: false, original: originalFile))

        let coerced = ProcessingSubtitleChoice(choice: .subtitleFile, language: nil)
            .allowed(offersUntranslatedFile: false, defaultLanguage: "zh-Hans")
        XCTAssertEqual(coerced, ProcessingSubtitleChoice(choice: .subtitleFile, language: "zh-Hans"))
        let burnOriginal = ProcessingSubtitleChoice(choice: .burnIn, language: nil)
        XCTAssertEqual(burnOriginal.allowed(offersUntranslatedFile: false, defaultLanguage: "zh-Hans"), burnOriginal)
    }

    func testTheSheetShowsStepsInWordsAndNothingWhenNothingChanges() throws {
        let sheet = try source("LibraryProcessingOptionsSheet.swift")
        let subtitle = try XCTUnwrap(slice(sheet, from: "private var subtitleSection", to: "private func choiceTitleKey"))
        XCTAssertTrue(subtitle.contains(".pickerStyle(.segmented)"))
        XCTAssertTrue(subtitle.contains("ForEach(AddChoice.allCases)"))
        XCTAssertTrue(subtitle.contains("Picker(localizer.t(L.Add.translateInto)"))
        XCTAssertTrue(subtitle.contains("L.Add.noTranslation"))
        let plan = try XCTUnwrap(slice(sheet, from: "private var planSection", to: "// MARK: Buttons"))
        XCTAssertTrue(plan.contains("!plan.steps.isEmpty"), "无变化时整组不显示")
        XCTAssertFalse(plan.contains("arrow.triangle.2.circlepath"), "步骤只用文字")
        XCTAssertFalse(sheet.contains(".foregroundStyle(.orange)\n                }"), "只有三角图标是橙色")
        for gone in ["L.Library.reprocessNoOverwrite", "L.Library.reprocessNoPlan", "targetLanguagePicker"] {
            XCTAssertFalse(sheet.contains(gone), gone)
        }
        XCTAssertEqual(Localizer(language: .zhHans).t(L.Library.reprocessRequiresOriginal).contains("请"), false)
    }

    func testAQueuedTaskCanKeepItsSubtitleWithoutTranslation() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("u5-queued-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = ViewModel(updater: UpdateService(startsUpdater: false))
        let english = SubtitleChoice(languageCode: "en", label: "en", sourceKind: .manual, provider: "youtube")
        let info = VideoInfo(
            sourceURL: "https://www.youtube.com/watch?v=abc", videoID: "abc", title: "video", durationText: nil,
            thumbnailURL: nil, uploader: nil, formats: [FormatChoice(id: "best", label: "Best")], subtitles: [english]
        )
        let request = DownloadRequest(
            url: info.sourceURL, videoID: info.videoID, formatID: "best",
            subtitleLangs: ["en"], autoSubtitleLangs: [], subtitleTracks: [english],
            primarySubtitleTrackID: english.id, preferredSubtitleLanguageCode: "en",
            subtitleSourcePolicy: .autoBest, destinationDirectory: directory, preferredTitle: "video"
        )
        let id = model.queue.enqueue(
            info: info, request: request, chineseMode: .srtOnly, settings: AppSettings(), startImmediately: false
        )
        defer { model.queue.remove(id) }
        func item() throws -> QueueManager.QueueItem { try XCTUnwrap(model.queue.items.first { $0.id == id }) }
        let off = LibraryProcessingConfiguration(subtitleMode: ChineseSubtitleMode.off.rawValue)

        XCTAssertTrue(model.updateQueuedTaskConfiguration(id: id, configuration: off, keepsSourceSubtitle: true))
        XCTAssertTrue(ViewModel.keepsSourceSubtitle(try item()), "字幕文件 + 不翻译")
        XCTAssertEqual(try item().request.primarySubtitleTrack?.languageCode, "en")
        XCTAssertEqual(try item().chineseMode, .off)

        // "Video only" really drops the subtitle: reopened, the sheet reads it as
        // video only, and a later edit cannot turn it back into a subtitle file.
        let srt = LibraryProcessingConfiguration(subtitleMode: ChineseSubtitleMode.srtOnly.rawValue)
        XCTAssertTrue(model.updateQueuedTaskConfiguration(id: id, configuration: srt))
        XCTAssertTrue(model.updateQueuedTaskConfiguration(id: id, configuration: off, keepsSourceSubtitle: false))
        XCTAssertFalse(ViewModel.keepsSourceSubtitle(try item()), "只下载视频")
        XCTAssertNil(try item().request.primarySubtitleTrack)
        XCTAssertTrue(try item().request.subtitleLangs.isEmpty)
        XCTAssertTrue(model.updateQueuedTaskConfiguration(id: id, configuration: off))
        XCTAssertFalse(ViewModel.keepsSourceSubtitle(try item()), "另一次修改不会把字幕加回来")
        // Back to a subtitle file: the same subtitle is picked again.
        XCTAssertTrue(model.updateQueuedTaskConfiguration(id: id, configuration: srt))
        XCTAssertEqual(try item().request.primarySubtitleTrack?.languageCode, "en")
        XCTAssertEqual(try item().chineseMode, .srtOnly)
    }

    // MARK: Backup and recovery

    func testTheBackupAndRecoverySheetsUseTheDefaultButtonAndSayWhatHappened() throws {
        let views = try source("LibraryRestoreViews.swift")
        let backup = try XCTUnwrap(slice(views, from: "struct LibraryBackupSheet", to: "private func detail("))
        XCTAssertTrue(backup.contains("L.Library.backupRestoreConfirm"), "确认按钮叫“恢复”")
        XCTAssertFalse(backup.contains("L.Library.recoverToLibrary"))
        XCTAssertFalse(backup.contains(".help(backup.url"), "不显示内部文件名")
        XCTAssertTrue(backup.contains(".padding(Spacing.xxl)"))
        XCTAssertEqual(localizer.t(L.Library.backupRestoreConfirm), "恢复")

        let recovery = try source("Shared/LibraryRecoverySheet.swift")
        XCTAssertFalse(recovery.contains(".borderedProminent"), "默认按钮不加额外样式")
        XCTAssertTrue(recovery.contains(".keyboardShortcut(.defaultAction)"))
        XCTAssertFalse(recovery.contains("spacing: 16") || recovery.contains("padding(24)"), "间距用 token")
        XCTAssertEqual(localizer.t(L.Library.notNow), "取消")

        let model = try source("LibraryWorkspaceModel.swift")
        let add = try XCTUnwrap(slice(model, from: "func importRecoveredVideos()", to: "func dismissRecovery()"))
        XCTAssertTrue(add.contains("showToast(CoreL10n.t(L.Library.recoveryAdded, added))"), "加入后有反馈")
        let scan = try XCTUnwrap(slice(model, from: "private func discoverRecoveryIfNeeded()", to: "private func videosMissingFromLibrary()"))
        XCTAssertFalse(scan.contains("showToast"), "自动扫描出错只写日志")
        XCTAssertTrue(scan.contains("DiagnosticLog.shared.error("))
        XCTAssertEqual(localizer.t(L.Library.recoveryAdded, 3), "已加入 3 个视频")
    }

    // MARK: Export panel

    func testTheExportPanelShowsOnlyRowsThatCanChange() {
        XCTAssertEqual(SubtitleExportPanel.rows(contentCount: 1, offersGlosses: false), [.format])
        XCTAssertEqual(SubtitleExportPanel.rows(contentCount: 3, offersGlosses: false), [.format, .content])
        XCTAssertEqual(SubtitleExportPanel.rows(contentCount: 3, offersGlosses: true), [.format, .content, .glosses])
        XCTAssertEqual(SubtitleExportPanel.rows(contentCount: 1, offersGlosses: true), [.format, .glosses])
        XCTAssertEqual(localizer.t(L.Export.withGlosses), "带名词注释")
        // A video with glosses whose only content is the original: the checkbox could never be ticked.
        XCTAssertFalse(SubtitleExportPanel.showsGlosses(true, contents: [.original]))
        XCTAssertTrue(SubtitleExportPanel.showsGlosses(true, contents: [.original, .translation]))
        XCTAssertFalse(SubtitleExportPanel.showsGlosses(false, contents: [.translation]))
    }

    func testTheExportPanelUsesSpacingTokens() throws {
        let export = try source("LibraryWorkspaceModel+Export.swift")
        XCTAssertFalse(export.contains("rowSpacing = 8"))
        XCTAssertFalse(export.contains("constant: 12)"))
        XCTAssertFalse(export.contains("contentPopUp.isEnabled = contents.count > 1"), "一种内容时整行不显示，而不是变灰")
    }

    // MARK: Helpers

    private func source(_ fileName: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(
            contentsOf: root.appendingPathComponent("Sources/Moongate").appendingPathComponent(fileName),
            encoding: .utf8
        )
    }

    private func slice(_ source: String, from: String, to: String) -> String? {
        guard let start = source.range(of: from) else { return nil }
        guard let end = source.range(of: to, range: start.upperBound..<source.endIndex) else {
            return String(source[start.lowerBound...])
        }
        return String(source[start.lowerBound..<end.lowerBound])
    }
}
