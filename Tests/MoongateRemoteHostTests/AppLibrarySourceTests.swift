import Foundation
import MoongateCore
import MoongateRemoteCore
@testable import MoongateRemoteHost
import XCTest

/// The host over a fake app: adds and controls reach the app only with the
/// paid yes they need, and the event stream stays quiet about progress.
@MainActor
final class AppLibrarySourceTests: XCTestCase {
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

    // MARK: Adding

    func testThePreviewSaysWhatWouldBePaid() async throws {
        bridge.plan = translatingPlan(Fixture.deepSeek())
        let preview = try await source.previewAdd(AddRequest(links: [link], output: .subtitleFile, targetLanguage: "zh-Hans"), device: Fixture.device)
        XCTAssertEqual(preview.links, [link])
        XCTAssertEqual(preview.paidSteps, [.translation])
        XCTAssertEqual(preview.paidService, "DeepSeek")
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

    // MARK: Events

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
