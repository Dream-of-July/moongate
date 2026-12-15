import Foundation
@testable import MoongateCore
import MoongateMobileCore
import XCTest
@testable import Moongate

/// The one status line under a cover and in the list's status column. Only a finished
/// video says where and when it came from (the list has its own columns for that);
/// every other video says where it stands, a running one with its step and the time
/// left. Waiting for a choice or for a yes is not a failure, so not orange.
@MainActor
final class StatusLineRuleTests: XCTestCase {
    private let localizer = Localizer(language: .zhHans)
    private let added = Date(timeIntervalSince1970: 1_700_000_000)
    private let link = "https://www.youtube.com/watch?v=jNQXAC9IVRw"

    private struct Row {
        let name: String
        let change: (inout QueueManager.QueueItem) -> Void
        let cover: String
        /// The list's status column; nil: the same as the cover.
        var list: String?
        let tone: LibraryStatusLine.Tone
        var symbol: String?
    }

    func testEveryStateHasItsOwnLine() {
        let site = LinkFailureClassifier.displayHost(for: link)
        let date = added.formatted(date: .abbreviated, time: .omitted)
        let paidReason = PipelineRunner.awaitingConfirmationReason(for: .translation)
        let rows: [Row] = [
            Row(name: "finished", change: { $0.stage = .done }, cover: "\(site) · \(date)", list: "", tone: .normal),
            Row(name: "draft", change: { $0.stage = .queued }, cover: "未开始", tone: .normal, symbol: "clock"),
            Row(name: "waiting for a slot", change: {
                $0.stage = .queued
                $0.task = Task {}
            }, cover: "排队中", tone: .normal, symbol: "clock"),
            Row(name: "downloading", change: {
                $0.stage = .downloading
                $0.progress = 0.4
                $0.speedText = "2.0 MiB/s"
                $0.remainingSeconds = 150
            }, cover: "正在下载 · 剩余 3 分钟", tone: .active),
            Row(name: "estimate", change: {
                $0.stage = .downloading
                $0.remainingSeconds = 600
                $0.remainingIsApproximate = true
            }, cover: "正在下载 · 约 10 分钟", tone: .active),
            Row(name: "no estimate yet", change: {
                $0.stage = .downloading
                $0.isEstimatingRemaining = true
            }, cover: "正在下载", tone: .active),
            Row(name: "translating while converting", change: {
                $0.stage = .translating
                $0.backgroundConversionProgress = 0.4
            }, cover: "正在翻译字幕", tone: .active),
            Row(name: "paused", change: {
                $0.stage = .downloading
                $0.isPaused = true
                $0.remainingSeconds = 150
            }, cover: "已暂停", tone: .normal, symbol: "pause.circle.fill"),
            Row(name: "cancelling", change: { $0.stage = .cancelling }, cover: "正在取消…", tone: .normal),
            Row(name: "cancelled", change: { $0.stage = .cancelled }, cover: "已取消", tone: .normal),
            Row(name: "failed", change: {
                $0.stage = .failed("Network is unreachable")
                $0.failure = MoongateCore.Failure(kind: .network, stage: .download)
            }, cover: "处理失败", tone: .warning, symbol: "exclamationmark.triangle.fill"),
            Row(name: "partly finished", change: {
                $0.stage = .done
                $0.partialFailure = true
                $0.statusText = "字幕没有完成"
            }, cover: "视频已保存，字幕未完成", tone: .warning),
            Row(name: "asks which subtitle", change: { item in
                item.request = Self.askingRequest(link: self.link)
                item.chineseMode = .srtOnly
                item.stage = .failed("waiting")
                item.awaitingSubtitleSourceChoice = true
            }, cover: "等你选择字幕来源", tone: .normal, symbol: "captions.bubble"),
            Row(name: "waits for a yes to pay", change: {
                $0.stage = .failed(paidReason)
                $0.statusText = paidReason
                $0.failure = MoongateCore.Failure(kind: .other, stage: .translate)
                $0.awaitingPaidConfirmation = .translation
            }, cover: "等你确认", tone: .normal, symbol: "pause.circle"),
        ]
        for row in rows {
            var item = makeItem()
            row.change(&item)
            let card = card(for: item)
            XCTAssertEqual(card.statusText(in: .cover), row.cover, row.name)
            XCTAssertEqual(card.statusText(in: .listColumn), row.list ?? row.cover, row.name)
            XCTAssertEqual(card.status.tone, row.tone, row.name)
            XCTAssertEqual(card.status.isComplete, row.name == "finished", row.name)
            if let symbol = row.symbol { XCTAssertEqual(card.status.symbol, symbol, row.name) }
            // Speed and conversion percentages stay in the task popover.
            XCTAssertFalse(card.statusText(in: .cover).contains("MiB/s"), row.name)
            XCTAssertFalse(card.statusText(in: .cover).contains("%"), row.name)
        }
    }

    func testThePopoverKeepsTheFullLine() {
        var item = makeItem()
        item.stage = .translating
        item.speedText = "2.0 MiB/s"
        item.remainingSeconds = 150
        item.backgroundConversionProgress = 0.4
        let card = card(for: item)
        let detail = card.activity?.detail ?? ""
        XCTAssertTrue(detail.contains("2.0 MiB/s"), detail)
        XCTAssertTrue(detail.contains("转换格式 40%"), detail)
        XCTAssertTrue(detail.contains("剩余 3 分钟"), detail)
        XCTAssertEqual(card.statusText(in: .cover), "正在翻译字幕 · 剩余 3 分钟")
    }

    /// A finished video's line is its site and date even when it still has something
    /// to say: since U5 that note is in the inspector, not on the cover or in the list.
    func testAFinishedVideosNoteIsInTheInspectorNotOnTheCover() {
        var item = makeItem()
        item.stage = .done
        item.playbackConversionNote = "kept"
        let card = card(for: item)
        let note = card.note
        XCTAssertNotNil(note)
        let site = LinkFailureClassifier.displayHost(for: link)
        let date = added.formatted(date: .abbreviated, time: .omitted)
        XCTAssertEqual(card.statusText(in: .cover), "\(site) · \(date)")
        XCTAssertEqual(card.statusText(in: .listColumn), "")
        XCTAssertEqual(BrowseAccessibility.coverValue(card, localizer: localizer), "\(site), \(date)")
        XCTAssertEqual(InspectorStatusRow.make(card: card, action: nil, asksForSubtitleChoice: false), .note(note ?? ""))
    }

    func testVoiceOverReadsWhatTheCoverShows() {
        var finished = makeItem()
        finished.stage = .done
        let site = LinkFailureClassifier.displayHost(for: link)
        let date = added.formatted(date: .abbreviated, time: .omitted)
        XCTAssertEqual(BrowseAccessibility.coverValue(card(for: finished), localizer: localizer), "\(site), \(date)")

        var draft = makeItem()
        draft.stage = .queued
        XCTAssertEqual(BrowseAccessibility.coverValue(card(for: draft), localizer: localizer), "未开始")
    }

    /// Waiting for a yes to a paid step is not broken: it says so in the neutral colour,
    /// stays in Needs Attention, explains the cost, and its one button names the step.
    func testAPaidStepWaitsForAYesInsteadOfFailing() {
        for (stage, button) in [(JobRecord.PaidStage.translation, "继续翻译"), (.cloudRecognition, "继续识别")] {
            var item = makeItem()
            let reason = PipelineRunner.awaitingConfirmationReason(for: stage)
            item.stage = .failed(reason)
            item.statusText = reason
            item.failure = MoongateCore.Failure(kind: .other, stage: stage == .translation ? .translate : .transcribe)
            item.awaitingPaidConfirmation = stage
            let processing = LibraryWorkspaceModel.recordedProcessing(for: item, at: added)
            XCTAssertTrue(processing.state.needsAttention, "Listed under Needs Attention")
            let card = card(for: item, action: .continuePaid(stage))
            XCTAssertEqual(card.status.text, "等你确认")
            XCTAssertNotEqual(card.status.tone, .warning)
            XCTAssertEqual(card.failure?.message, reason, "The sentence says it may cost money")
            XCTAssertEqual(LibraryDisplay.actionTitle(.continuePaid(stage), localizer: localizer), button)
            XCTAssertEqual(LibraryDisplay.actionSymbol(.continuePaid(stage)), "play.fill")
        }
        XCTAssertEqual(
            LibraryDisplay.actionTitle(.continuePaid(.translation), localizer: Localizer(language: .en)),
            "Continue Translating"
        )
        XCTAssertEqual(
            LibraryDisplay.actionTitle(.continuePaid(.cloudRecognition), localizer: Localizer(language: .zhHant)),
            "繼續辨識"
        )
    }

    /// A link still being added waits in the same words as a task, and its title is the
    /// link without the parts every link has.
    func testALinkCardWaitsInTheSameWordsAndShowsAShortTitle() {
        let entry = AddQueue.Entry(
            id: UUID(), link: link, configuration: QueuedProcessingConfiguration(), addedAt: added, state: .waiting
        )
        let card = AddQueue.card(for: entry, localizer: localizer)
        XCTAssertEqual(card.status.text, "排队中")
        XCTAssertEqual(card.status.tone, .normal, "Waiting is not the accent colour")
        XCTAssertEqual(card.title, "youtube.com/watch?v=jNQXAC9IVRw")
        XCTAssertEqual(card.linkHelp, link, "The whole link stays in the tooltip")
        XCTAssertEqual(AddQueue.shortLink("http://WWW.example.com/a"), "example.com/a")
        XCTAssertEqual(AddQueue.shortLink("example.com/a"), "example.com/a")
        XCTAssertEqual(AddQueue.shortLink("https://"), "https://", "Nothing left: the link as it is")

        let failed = AddQueue.Entry(
            id: UUID(), link: link, configuration: QueuedProcessingConfiguration(), addedAt: added,
            state: .failed(NewDownloadIssue(
                url: link, host: "youtube.com", reason: CoreL10n.t(L.Download.failureUnknown),
                detail: "Video unavailable", kind: .other, recovery: .retry, keepsLink: true
            ))
        )
        XCTAssertEqual(AddQueue.card(for: failed, localizer: localizer).linkHelp, link + "\nVideo unavailable")
    }

    // MARK: Helpers

    private func card(for item: QueueManager.QueueItem, action: LibraryWorkspaceModel.ItemAction? = nil) -> ItemCard {
        let processing = LibraryWorkspaceModel.recordedProcessing(for: item, at: added)
        let library = MoongateCore.LibraryItem(
            title: item.title,
            source: LibrarySourceDescriptor(urlString: link),
            versions: [LibraryVersion(number: 1, processing: processing)],
            createdAt: added
        )
        return BrowseModel.card(
            for: library, processing: processing, details: LibraryWorkspaceModel.liveDetails(for: item),
            action: action, localizer: localizer
        )
    }

    /// A request whose video has its own subtitle in the target language, not chosen yet.
    private static func askingRequest(link: String) -> DownloadRequest {
        let source = SubtitleChoice(languageCode: "en", label: "English", sourceKind: .manual, provider: "youtube")
        let target = PlatformTargetSubtitle.marked(
            SubtitleChoice(languageCode: "zh-Hans", label: "Chinese (Simplified)", sourceKind: .manual, provider: "youtube"),
            use: .ask,
            aiFallbackAllowed: true
        )
        return DownloadRequest(
            url: link, videoID: "jNQXAC9IVRw", formatID: "best",
            subtitleLangs: ["en", "zh-Hans"], autoSubtitleLangs: [],
            subtitleTracks: [source, target], primarySubtitleTrackID: source.id,
            destinationDirectory: FileManager.default.temporaryDirectory
        )
    }

    private func makeItem() -> QueueManager.QueueItem {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("status-lines", isDirectory: true)
        return QueueManager.QueueItem(
            id: UUID(),
            libraryItemID: UUID(),
            libraryVersionID: UUID(),
            title: "Me at the zoo",
            thumbnailURL: nil,
            info: VideoInfo(
                sourceURL: link, videoID: "jNQXAC9IVRw",
                title: "Me at the zoo", durationText: nil, thumbnailURL: nil, uploader: nil,
                formats: [], subtitles: []
            ),
            request: DownloadRequest(
                url: link, videoID: "jNQXAC9IVRw", formatID: "best",
                subtitleLangs: [], autoSubtitleLangs: [],
                destinationDirectory: directory
            ),
            chineseMode: .off,
            settings: AppSettings(),
            stage: .queued,
            progressPlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: false, shouldBurn: false),
            workPlan: TaskWorkPlan(queuePlan: QueueProgressPlan(shouldTranscode: false, shouldTranslate: false, shouldBurn: false)),
            resultFiles: [],
            isPaused: false,
            control: TaskControlToken(),
            skipDownloadWhenStarted: false
        )
    }
}
