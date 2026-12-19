import Foundation
import AppKit
import MoongateCore
import MoongateRemoteCore
@testable import MoongateRemoteHost
import XCTest

/// The host over a fake app: adds and controls reach the app only with the
/// paid yes they need, and the event stream stays quiet about progress.
@MainActor
final class AppLibrarySourceTests: XCTestCase {
    func testOversizedSummaryPreservesTextAndClockWhenResizing() throws {
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1240, pixelsHigh: 720,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let data = try XCTUnwrap(image.representation(using: .jpeg, properties: [:]))
        let source = RemoteSummary(cueCount: 2, overview: "Intro", relations: [], chapters: [
            .init(title: "Chapter", lead: "Lead", seconds: 4, jpeg: data, frameSeconds: 6,
                  paragraphs: [.init(kind: "example", text: "Example", seconds: 5)], relations: [])
        ])
        XCTAssertEqual(try AppLibrarySource.fitSummary(source), source)
        let limit = try RemoteJSON.encoder.encode(source).count / 2
        let smaller = try AppLibrarySource.fitSummary(source, limit: limit)
        XCTAssertLessThanOrEqual(try RemoteJSON.encoder.encode(smaller).count, limit)
        let first = try XCTUnwrap(smaller.chapters.first)
        XCTAssertEqual(first.paragraphs, source.chapters[0].paragraphs)
        XCTAssertEqual(first.seconds, 4)
        XCTAssertEqual(first.frameSeconds, 6)
        XCTAssertNotNil(NSBitmapImageRep(data: first.jpeg))
        XCTAssertThrowsError(try AppLibrarySource.fitSummary(source, limit: 10))
    }

    private var bridge: FakeBridge!
    private var source: AppLibrarySource!

    override func setUp() async throws {
        bridge = FakeBridge()
        source = AppLibrarySource(bridge: bridge, hostName: "Test Mac", fileIDSalt: Data(repeating: 3, count: 32), probe: MediaProbe(directory: nil))
    }

    private let link = "https://www.youtube.com/watch?v=abc"

    private func translatingPlan(_ settings: AppSettings) -> HostAddPlan {
        HostAddPlan(settings: settings, translates: true, picksSubtitleSource: true, policy: .forcePlatform)
    }

    private func failureCode(_ work: () async throws -> Void) async -> RemoteFailure.Code? {
        do {
            try await work()
            return nil
        } catch let failure as RemoteFailure {
            return failure.code
        } catch {
            XCTFail("unexpected \(error)")
            return nil
        }
    }

    func testDeviceLocalOnlineBookmarksAreNotFailedMacDownloads() async throws {
        var link = LibraryItem(title: "Online")
        link.onlinePlayback = true
        bridge.records = [HostLibraryRecord(item: link, live: nil, files: [])]
        let snapshot = try await source.librarySnapshot()
        XCTAssertTrue(snapshot.items.isEmpty)
    }

    // MARK: Adding

    func testThePreviewSaysWhatWouldBePaid() async throws {
        bridge.plan = translatingPlan(Fixture.deepSeek())
        let preview = try await source.previewAdd(AddRequest(links: [link], output: .subtitleFile, targetLanguage: "zh-Hans"), device: Fixture.device)
        XCTAssertEqual(preview.links, [link])
        XCTAssertEqual(preview.paidSteps, [.translation])
        XCTAssertEqual(preview.paidService, "DeepSeek")
    }

    func testOnlySelectedPhoneExtrasReachTheQueue() async throws {
        let request = AddRequest(links: [link], output: .burnIn, targetLanguage: "zh-Hans", screenText: true, glosses: true)
        for screen in [true, false] {
            for notes in [true, false] {
                var settings = Fixture.deepSeek()
                settings.screenTextEnabled = screen
                settings.screenTextJudgement = .textOnly
                settings.glossesEnabled = notes
                bridge.plan = translatingPlan(settings)
                var omitted = Set<AddPreview.PaidStep>()
                if !screen { omitted.insert(.screenText) }
                if !notes { omitted.insert(.glosses) }
                let selected = request.confirming([.translation, .screenText, .glosses], service: "DeepSeek", excluding: omitted)
                let result = try await source.add(selected, device: Fixture.device)
                XCTAssertEqual(result.started, [link])
                let choice = try XCTUnwrap(bridge.submittedChoices.last)
                XCTAssertEqual(choice.screenText, screen)
                XCTAssertEqual(choice.glosses, notes)
                XCTAssertEqual(choice.targetLanguage, "zh-Hans")
            }
        }
    }

    func testAPaidAddNeedsTheYesForEveryStep() async throws {
        bridge.plan = translatingPlan(Fixture.deepSeek())
        let unconfirmed = AddRequest(links: [link], output: .subtitleFile, targetLanguage: "zh-Hans")
        let code = await failureCode { _ = try await self.source.add(unconfirmed, device: Fixture.device) }
        XCTAssertEqual(code, .needsPaidConfirmation)

        let flagOnly = AddRequest(links: [link], output: .subtitleFile, targetLanguage: "zh-Hans", paidStepsConfirmed: true)
        let flagCode = await failureCode { _ = try await self.source.add(flagOnly, device: Fixture.device) }
        XCTAssertEqual(flagCode, .needsPaidConfirmation, "The steps the person saw must cover the steps now")
        XCTAssertEqual(bridge.submitted, [])

        let otherService = AddRequest(
            links: [link], output: .subtitleFile, targetLanguage: "zh-Hans",
            paidStepsConfirmed: true, confirmedPaidSteps: [.translation], confirmedPaidService: "OpenAI"
        )
        let serviceCode = await failureCode { _ = try await self.source.add(otherService, device: Fixture.device) }
        XCTAssertEqual(serviceCode, .needsPaidConfirmation, "A yes to one service is not a yes to another")
        XCTAssertEqual(bridge.submitted, [])

        let confirmed = AddRequest(
            links: [link], output: .subtitleFile, targetLanguage: "zh-Hans",
            paidStepsConfirmed: true, confirmedPaidSteps: [.translation], confirmedPaidService: "DeepSeek"
        )
        let reply = try await source.add(confirmed, device: Fixture.device)
        XCTAssertEqual(reply.started, [link])
        XCTAssertEqual(bridge.submitted, [[link]])
    }

    func testAnAddThatGrewAPaidStepSinceThePreviewIsAskedAgain() async throws {
        var settings = Fixture.deepSeek()
        settings.screenTextEnabled = true
        settings.screenTextJudgement = .textOnly
        bridge.plan = translatingPlan(settings)
        let saw = AddRequest(
            links: [link], output: .burnIn, targetLanguage: "zh-Hans", screenText: true,
            paidStepsConfirmed: true, confirmedPaidSteps: [.translation], confirmedPaidService: "DeepSeek"
        )
        let code = await failureCode { _ = try await self.source.add(saw, device: Fixture.device) }
        XCTAssertEqual(code, .needsPaidConfirmation)
        XCTAssertEqual(bridge.submitted, [])
    }

    func testScreenshotsTheMacWasNotAllowedToSendRejectTheAdd() async throws {
        var settings = Fixture.deepSeek()
        settings.screenTextJudgement = .textWithScreenshots
        settings.screenTextScreenshotConsentAccepted = false
        bridge.plan = translatingPlan(settings)
        let request = AddRequest(
            links: [link], output: .burnIn, targetLanguage: "zh-Hans", screenText: true,
            paidStepsConfirmed: true, confirmedPaidSteps: [.translation, .screenText], confirmedPaidService: "DeepSeek"
        )
        let reply = try await source.add(request, device: Fixture.device)
        XCTAssertEqual(reply.started, [])
        XCTAssertEqual(reply.rejected.map(\.reason), [PaidStepPlanner.screenshotConsentNeeded])
        XCTAssertEqual(bridge.submitted, [])
    }

    func testAFreeAddNeedsNoConfirmation() async throws {
        bridge.plan = translatingPlan(Fixture.apple())
        let reply = try await source.add(AddRequest(links: [link], output: .subtitleFile, targetLanguage: "zh-Hans"), device: Fixture.device)
        XCTAssertEqual(reply.started, [link])
        XCTAssertEqual(bridge.submitted, [[link]])
    }

    func testAnAddTheMacCannotRunIsRejectedNotAdded() async throws {
        var plan = translatingPlan(Fixture.deepSeek())
        plan.setupProblem = "翻译服务还没设置好"
        bridge.plan = plan
        let request = AddRequest(links: [link], output: .subtitleFile, targetLanguage: "zh-Hans", paidStepsConfirmed: true, confirmedPaidSteps: [.translation], confirmedPaidService: "DeepSeek")
        let preview = try await source.previewAdd(request, device: Fixture.device)
        XCTAssertEqual(preview.links, [])
        XCTAssertEqual(preview.rejected.map(\.reason), ["翻译服务还没设置好"])
        let reply = try await source.add(request, device: Fixture.device)
        XCTAssertEqual(reply.started, [])
        XCTAssertEqual(bridge.submitted, [])

        bridge.plan = nil
        let none = try await source.add(request, device: Fixture.device)
        XCTAssertEqual(none.rejected.map(\.reason), [AppLibrarySource.cannotAdd])
    }

    func testAnAddTheAppDoesNotTakeIsRefused() async {
        bridge.plan = translatingPlan(Fixture.apple())
        bridge.acceptsAdds = false
        let code = await failureCode { _ = try await self.source.add(AddRequest(links: [self.link], output: .videoOnly, targetLanguage: nil), device: Fixture.device) }
        XCTAssertEqual(code, .refused)
    }

    func testQualityIsReadInBothSpellings() throws {
        let long = try AppLibrarySource.choice(from: AddRequest(links: [], output: .videoOnly, targetLanguage: "zh-Hans", resolution: "2160p"))
        XCTAssertEqual(long.resolution, .upTo2160p)
        XCTAssertNil(long.targetLanguage, "A video alone is not translated")
        XCTAssertEqual(try AppLibrarySource.choice(from: AddRequest(links: [], output: .burnIn, targetLanguage: nil, resolution: "1080")).resolution, .upTo1080p)
        XCTAssertEqual(try AppLibrarySource.choice(from: AddRequest(links: [], output: .burnIn, targetLanguage: nil, resolution: "best")).resolution, .best)
        XCTAssertNil(try AppLibrarySource.choice(from: AddRequest(links: [], output: .burnIn, targetLanguage: nil)).resolution)
        XCTAssertThrowsError(try AppLibrarySource.choice(from: AddRequest(links: [], output: .burnIn, targetLanguage: nil, resolution: "8k")))
    }

    func testTheOptionsCarryTheMacsDefaults() async throws {
        bridge.defaults = HostAddDefaults(
            choice: HostAddChoice(output: .burnIn, targetLanguage: "zh-Hant", resolution: .upTo1080p, glosses: true),
            languages: [.init(code: "zh-Hans", name: "简体中文"), .init(code: "zh-Hant", name: "繁體中文")],
            canTranslate: true,
            settings: Fixture.deepSeek()
        )
        let options = try await source.addOptions(device: Fixture.device)
        XCTAssertEqual(options.defaults.output, .burnIn)
        XCTAssertEqual(options.defaults.targetLanguage, "zh-Hant")
        XCTAssertEqual(options.defaults.resolution, "1080p")
        XCTAssertTrue(options.defaults.glosses)
        XCTAssertEqual(options.languages.map(\.code), ["zh-Hans", "zh-Hant"])
        XCTAssertEqual(options.resolutions, ["best", "2160p", "1440p", "1080p", "720p"])
        XCTAssertEqual(options.translationService, "DeepSeek")

        bridge.defaults.settings = Fixture.apple()
        let free = try await source.addOptions(device: Fixture.device)
        XCTAssertNil(free.translationService)
    }

    // MARK: Controls

    private func waitingTask(_ facts: TaskFacts) -> String {
        bridge.facts = [facts]
        return HostTaskRef.queue(facts.id).id
    }

    func testOnlyTheConfirmationContinuesAPaidStop() async throws {
        let facts = TaskFacts(id: UUID(), libraryItemID: UUID(), title: "Video", stage: .failed(""), awaitingPaidConfirmation: true)
        let id = waitingTask(facts)

        for action: RemoteTask.Action in [.resume, .retry] {
            let code = await failureCode { try await self.source.control(ControlRequest(taskID: id, action: action, paidStepsConfirmed: true), device: Fixture.device) }
            XCTAssertEqual(code, .needsPaidConfirmation, "\(action)")
        }
        XCTAssertTrue(bridge.performed.isEmpty)

        try await source.control(ControlRequest(taskID: id, action: .confirmPaid), device: Fixture.device)
        XCTAssertEqual(bridge.performed.map(\.0), [.confirmPaid])
        XCTAssertEqual(bridge.performed.map(\.1), [.queue(facts.id)])
    }

    func testAPaidRetryNeedsTheFlag() async throws {
        let facts = TaskFacts(
            id: UUID(), libraryItemID: UUID(), title: "Video", stage: .failed("network"),
            retryPlan: PaidStepPlanner.Plan(steps: [.translation], service: "DeepSeek")
        )
        let id = waitingTask(facts)
        let code = await failureCode { try await self.source.control(ControlRequest(taskID: id, action: .retry), device: Fixture.device) }
        XCTAssertEqual(code, .needsPaidConfirmation)
        XCTAssertTrue(bridge.performed.isEmpty)

        let flagOnly = await failureCode { try await self.source.control(ControlRequest(taskID: id, action: .retry, paidStepsConfirmed: true), device: Fixture.device) }
        XCTAssertEqual(flagOnly, .needsPaidConfirmation, "the yes names the steps and the service")
        let current = await source.task(id: id)
        let plan = try XCTUnwrap(current?.paidPlan(for: .retry))
        try await source.control(ControlRequest(taskID: id, confirming: plan), device: Fixture.device)
        XCTAssertEqual(bridge.performed.map(\.0), [.retry])
    }

    func testAControlTheAppCouldNotRunIsReported() async {
        let id = waitingTask(TaskFacts(id: UUID(), libraryItemID: UUID(), title: "Video", stage: .downloading))
        bridge.performResult = false
        let code = await failureCode { try await self.source.control(ControlRequest(taskID: id, action: .pause), device: Fixture.device) }
        XCTAssertEqual(code, .refused)
        let missing = await failureCode { try await self.source.control(ControlRequest(taskID: "q-" + UUID().uuidString, action: .pause), device: Fixture.device) }
        XCTAssertEqual(missing, .notFound)
    }

    func testLinksBeingAddedAreTasksTheirRetryIsChecked() async throws {
        let add = HostPendingAdd(
            id: UUID(), link: link, state: .failed("打不开"), addedAt: Date(),
            plan: translatingPlan(Fixture.deepSeek())
        )
        bridge.pending = [add]
        let id = HostTaskRef.pendingAdd(add.id).id
        let task = await source.task(id: id)
        XCTAssertEqual(task?.paidActions, [.retry])
        XCTAssertEqual(source.box.tasks().map(\.id), [id])

        let code = await failureCode { try await self.source.control(ControlRequest(taskID: id, action: .retry), device: Fixture.device) }
        XCTAssertEqual(code, .needsPaidConfirmation)
        let plan = try XCTUnwrap(task?.paidPlan(for: .retry))
        try await source.control(ControlRequest(taskID: id, confirming: plan), device: Fixture.device)
        XCTAssertEqual(bridge.performed.map(\.1), [.pendingAdd(add.id)])
    }

    // MARK: Files

    func testAnUnknownFileIsNotFound() async {
        let code = await failureCode { _ = try await self.source.file(id: "0123456789abcdef") }
        XCTAssertEqual(code, .notFound)
    }

    func testTheSnapshotServesOnlyFilesInsideTheLibrary() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("v1", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let videoURL = root.appendingPathComponent("video.mp4")
        try Data(repeating: 1, count: 128).write(to: videoURL)
        let video = try LibraryArtifact(role: .video, relativePath: "video.mp4", size: 128)
        let version = LibraryVersion(number: 1, processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1), artifacts: [video])
        let item = MoongateCore.LibraryItem(title: "Video", versions: [version])
        bridge.records = [HostLibraryRecord(item: item, files: [HostArtifactFile(artifact: video, url: videoURL, root: root)])]

        let snapshot = try await source.librarySnapshot()
        let file = try XCTUnwrap(snapshot.items.first?.files.first)
        XCTAssertEqual(snapshot.items.first?.state, .ready)
        XCTAssertFalse(file.id.contains("video"))
        XCTAssertEqual(file.role, .original)
        let served = try await source.file(id: file.id)
        XCTAssertEqual(served.size, 128)

        // Replaced on the Mac: the old id stops working.
        try Data(repeating: 1, count: 129).write(to: videoURL)
        let code = await failureCode { _ = try await self.source.file(id: file.id) }
        XCTAssertEqual(code, .notFound)
    }

    // MARK: Subtitles

    /// A version with one local-recognition subtitle, its first cue at `start` seconds.
    private func subtitledItem(in folder: URL, start: Int) throws -> (MoongateCore.LibraryItem, URL) {
        let root = folder.appendingPathComponent("v1", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("video.local-asr.en.srt")
        try Self.srt(start: start).write(to: url, atomically: true, encoding: .utf8)
        let subtitle = try LibraryArtifact(role: .sourceSubtitle, relativePath: url.lastPathComponent, size: 64)
        let version = LibraryVersion(number: 1, processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1), artifacts: [subtitle])
        let item = MoongateCore.LibraryItem(title: "Video", versions: [version])
        bridge.records = [HostLibraryRecord(item: item, files: [HostArtifactFile(artifact: subtitle, url: url, root: root)])]
        return (item, url)
    }

    func testPhoneGetsOnlyVisibleScreenTranslationsEvenBetweenCues() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("video.zh.screen.json")
        let box = ScreenTextBox(x: 0.15, y: 0.2, width: 0.16, height: 0.06)
        let screen = ScreenTextDocument(targetLanguage: "zh-Hans", items: [
            .init(id: "1", start: 2, end: 9, box: box, original: "Award", translation: "年度大奖", decision: .shown, reason: .important),
            .init(id: "2", start: 12, end: 16, box: box, original: "Logo", translation: "隐藏", decision: .hidden, reason: .watermark)
        ])
        try screen.write(to: url)
        let artifact = try LibraryArtifact(role: .screenText, relativePath: url.lastPathComponent, size: 100)
        let version = LibraryVersion(number: 1, processing: ProcessingSummary(state: .completed, stage: .complete, progress: 1), artifacts: [artifact])
        let item = MoongateCore.LibraryItem(title: "Title", versions: [version])
        bridge.records = [HostLibraryRecord(item: item, files: [.init(artifact: artifact, url: url, root: root)])]
        let result = try await source.subtitles(itemID: item.id.uuidString)
        XCTAssertTrue(result.cues.isEmpty)
        let labels = try XCTUnwrap(result.screenLabels)
        XCTAssertEqual(labels.map(\.text), ["年度大奖"])
        let label = try XCTUnwrap(labels.first)
        XCTAssertTrue(label.visible(at: 2))
        XCTAssertFalse(label.visible(at: 9))
    }

    private static func srt(start: Int) -> String {
        "1\n00:00:0\(start),000 --> 00:00:0\(start + 1),000\nHello there\n"
    }

    func testThePhoneGetsTheSubtitlesAfterTheMacPutsTheirTimesRight() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (item, url) = try subtitledItem(in: folder, start: 5)
        // The check rewrites the file, as the clock repair does.
        bridge.subtitleCheck = { _ in try? Self.srt(start: 3).write(to: url, atomically: true, encoding: .utf8) }

        let subtitles = try await source.subtitles(itemID: item.id.uuidString)
        XCTAssertEqual(bridge.subtitleChecks, 1)
        XCTAssertEqual(subtitles.cues.first?.start ?? -1, 3, accuracy: 0.001)
        XCTAssertEqual(subtitles.cues.first?.original, "Hello there")
    }

    func testASlowTimeCheckDoesNotHoldThePhoneBack() async throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (item, _) = try subtitledItem(in: folder, start: 5)
        source = AppLibrarySource(
            bridge: bridge, hostName: "Test Mac", fileIDSalt: Data(repeating: 3, count: 32), probe: MediaProbe(directory: nil),
            subtitleCheckWait: .milliseconds(100)
        )
        bridge.subtitleCheck = { _ in try? await Task.sleep(for: .seconds(3)) }

        let clock = ContinuousClock()
        let started = clock.now
        let subtitles = try await source.subtitles(itemID: item.id.uuidString)
        XCTAssertLessThan(clock.now - started, .seconds(2))
        // As the files were: the check finishes on its own later.
        XCTAssertEqual(subtitles.cues.first?.start ?? -1, 5, accuracy: 0.001)
    }

    // MARK: Events

    func testEachTaskSubscriberIsGreetedEvenWhenTheTaskListIsUnchanged() async throws {
        let hub = EventHub()
        let feed = ChangeFeed(box: source.box, hub: hub)
        let (first, firstContinuation) = AsyncStream<RemoteEvent>.makeStream()
        let firstID = try XCTUnwrap(hub.add(firstContinuation))
        feed.greet(firstID)

        let (second, secondContinuation) = AsyncStream<RemoteEvent>.makeStream()
        let secondID = try XCTUnwrap(hub.add(secondContinuation))
        feed.greet(secondID)
        hub.finishAll()

        var firstEvents: [RemoteEvent] = []
        var secondEvents: [RemoteEvent] = []
        for await event in first { firstEvents.append(event) }
        for await event in second { secondEvents.append(event) }
        XCTAssertEqual(firstEvents, secondEvents)
        XCTAssertEqual(secondEvents.count, 2)
        XCTAssertEqual(secondEvents.first, .tasks([]))
        XCTAssertEqual(secondEvents.last, .library(revision: source.box.revision()))
    }

    func testTheLibraryEventIsSentOnlyWhenTheRevisionChanges() async throws {
        let hub = EventHub()
        let feed = ChangeFeed(box: source.box, hub: hub)
        let (stream, continuation) = AsyncStream<RemoteEvent>.makeStream(bufferingPolicy: .unbounded)
        let id = try XCTUnwrap(hub.add(continuation))

        let item = MoongateCore.LibraryItem(
            title: "Video",
            versions: [LibraryVersion(number: 1, processing: ProcessingSummary(state: .downloading, stage: .download, progress: 0.1))]
        )
        bridge.records = [HostLibraryRecord(item: item)]
        feed.greet(id)

        // Progress alone: no library event.
        bridge.records = [HostLibraryRecord(item: item, live: ProcessingSummary(state: .downloading, stage: .download, progress: 0.9))]
        feed.changed(.library)
        feed.flush()

        // A new title: one library event.
        var renamed = item
        renamed.title = "Renamed"
        bridge.records = [HostLibraryRecord(item: renamed)]
        feed.changed(.library)
        feed.flush()

        // Tasks that did not change: nothing.
        feed.changed(.tasks)
        feed.flush()
        continuation.finish()

        var events: [RemoteEvent] = []
        for await event in stream { events.append(event) }
        XCTAssertEqual(events.count, 3, "\(events)")
        guard events.count == 3 else { return }
        XCTAssertEqual(events[0], .tasks([]))
        guard case .library(let first) = events[1], case .library(let second) = events[2] else {
            return XCTFail("\(events)")
        }
        XCTAssertNotEqual(first, second)
    }
}
