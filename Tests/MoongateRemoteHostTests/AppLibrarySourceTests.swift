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

    func testAddReplyUsesTheMacQueueAdmissionRatherThanEchoingNewTasks() async throws {
        bridge.plan = translatingPlan(Fixture.apple())
        let links = ["https://example.com/active", "https://example.com/fresh", "https://example.com/retry"]
        bridge.addAdmissions = zip(links, [HostAddAdmission.Disposition.alreadyQueued, .added, .retried])
            .map { .init(link: $0.0, disposition: $0.1) }
        let reply = try await source.add(AddRequest(links: links, output: .videoOnly, targetLanguage: nil), device: Fixture.device)
        XCTAssertEqual(reply.admissions, bridge.addAdmissions)
        XCTAssertEqual(reply.started, links, "Legacy clients can still decode the prior aggregate")
        XCTAssertEqual(reply.outcome(for: links[0]), .admitted(.alreadyQueued))
        XCTAssertFalse(reply.confirmedWholeSubmission(links))
        XCTAssertEqual(bridge.submitted, [links])
    }

    func testAllDuplicatesNeedNoPaidPromptButLaterIntakeStillRequiresIt() async throws {
        bridge.plan = translatingPlan(Fixture.deepSeek())
        bridge.activeAddLinks = [link]
        let request = AddRequest(links: [link], output: .subtitleFile, targetLanguage: "zh-Hans")
        let duplicatePreview = try await source.previewAdd(request, device: Fixture.device)
        XCTAssertTrue(duplicatePreview.paidSteps.isEmpty)
        XCTAssertEqual(duplicatePreview.queuedLinks, [link])
        XCTAssertTrue(duplicatePreview.linksNeedingSubmission.isEmpty)
        let duplicate = try await source.add(request, device: Fixture.device)
        XCTAssertEqual(duplicate.outcome(for: link), .admitted(.alreadyQueued))
        XCTAssertTrue(bridge.submitted.isEmpty)

        bridge.activeAddLinks = []
        let code = await failureCode { _ = try await self.source.add(request, device: Fixture.device) }
        XCTAssertEqual(code, .needsPaidConfirmation)
        XCTAssertTrue(bridge.submitted.isEmpty)
    }

    func testMixedDuplicateRetainsItsOutcomeWhenFreshLinkCannotRun() async throws {
        let duplicate = "https://example.com/active"
        bridge.activeAddLinks = [duplicate]
        let request = AddRequest(links: [duplicate, link], output: .subtitleFile, targetLanguage: "zh-Hans")

        let preview = try await source.previewAdd(request, device: Fixture.device)
        XCTAssertEqual(preview.queuedLinks, [duplicate])
        XCTAssertTrue(preview.linksNeedingSubmission.isEmpty)
        XCTAssertEqual(preview.rejected.map(\.link), [link])
        let reply = try await source.add(request, device: Fixture.device)
        XCTAssertEqual(reply.outcome(for: duplicate), .admitted(.alreadyQueued))
        XCTAssertEqual(reply.rejected.map(\.link), [link])
        XCTAssertTrue(bridge.submitted.isEmpty)

        bridge.plan = translatingPlan(Fixture.deepSeek())
        let paid = try await source.previewAdd(request, device: Fixture.device)
        XCTAssertEqual(paid.links, [duplicate, link], "Legacy clients retain accepted/no-op aggregate")
        XCTAssertEqual(paid.linksNeedingSubmission, [link], "The fee is for the unresolved candidate only")
        XCTAssertEqual(paid.paidSteps, [.translation])
        let refused = await failureCode { _ = try await self.source.add(request, device: Fixture.device) }
        XCTAssertEqual(refused, .needsPaidConfirmation)
        XCTAssertTrue(bridge.submitted.isEmpty)
        let confirmed = request.confirming(paid.paidSteps, service: paid.paidService, excluding: [])
        let mixed = try await source.add(confirmed, device: Fixture.device)
        XCTAssertEqual(mixed.outcome(for: duplicate), .admitted(.alreadyQueued))
        XCTAssertEqual(mixed.outcome(for: link), .admitted(.added))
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

    func testPairedReprocessCancelAndRetryPublishTheLatestQueueStates() async throws {
        // Exercise the real request handler, Host source/ControlGate, task
        // projection and subscriber feed using only neutral wire payloads.
        // The fake is the workspace/queue engine boundary, not an Iroh client.
        let phone = PairedDevice(id: "synthetic-c4-phone", name: "Test phone", model: "Test", pairedAt: Date(timeIntervalSince1970: 42))
        let gate = PairingGate(store: MemoryDeviceStore([phone]), now: { Date(timeIntervalSince1970: 42) })
        let host = try XCTUnwrap(source)
        let workspace = try XCTUnwrap(bridge)
        let handler = RemoteRequestHandler(source: host, gate: gate)
        func call(_ value: RemoteRequest) async throws -> RemoteReply {
            let wire = try RemoteJSON.decoder.decode(RemoteRequest.self, from: RemoteJSON.encoder.encode(value))
            return await handler.handle(wire, from: phone.id)
        }
        func reply<Value: Decodable>(_ value: RemoteReply, as type: Value.Type) throws -> Value {
            if case .failure(let failure) = value { throw failure }
            guard case .json(let data) = value else { throw C4FixtureFailure.missingReply }
            return try RemoteJSON.decoder.decode(type, from: data)
        }
        func refused(_ value: RemoteReply) -> RemoteFailure.Code? {
            guard case .failure(let error) = value else { return nil }
            return error.code
        }
        guard case .events(let events) = try await call(.subscribe) else { return XCTFail("paired subscription") }
        var snapshots: [[RemoteTask]] = []
        let listener = Task { @MainActor in
            do {
                for await event in events {
                    let wire = try RemoteJSON.decoder.decode(RemoteEvent.self, from: RemoteJSON.encoder.encode(event))
                    if case .tasks(let tasks) = wire { snapshots.append(tasks) }
                }
            } catch { XCTFail("event serialization: \(error)") }
        }
        defer {
            listener.cancel()
            host.close(reason: "Fixture ended")
        }
        func waitForSnapshot(_ matches: @MainActor ([RemoteTask]) -> Bool) async throws -> [RemoteTask] {
            // Observe real deferred Host changes, without guessing a sleep
            // or letting a missing event block the test.
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while ContinuousClock.now < deadline {
                if let current = snapshots.last, matches(current) { return current }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw C4FixtureFailure.missingSnapshot
        }
        func task(_ id: UUID, matching matches: @MainActor (RemoteTask) -> Bool) async throws -> RemoteTask {
            let wireID = HostTaskRef.queue(id).id
            let current = try await waitForSnapshot { list in list.contains { $0.id == wireID && matches($0) } }
            return try XCTUnwrap(current.first { $0.id == wireID })
        }
        func setStage(_ id: UUID, _ stage: TaskFacts.Stage, phase: QueueProgressPhase? = nil,
                      retryPlan: PaidStepPlanner.Plan = .free) throws {
            let index = try XCTUnwrap(workspace.facts.firstIndex { $0.id == id })
            workspace.facts[index].stage = stage
            workspace.facts[index].phase = phase
            workspace.facts[index].retryPlan = retryPlan
            workspace.handler?(.tasks)
        }

        let cancelItem = UUID(), retryItem = UUID(), cancelID = UUID(), retryID = UUID()
        let jobs = [cancelItem: cancelID, retryItem: retryID]
        workspace.onReprocess = { [weak workspace] item, _ in
            guard let workspace, let id = jobs[item] else { return }
            workspace.facts.append(.init(id: id, libraryItemID: item, title: "Neutral clip", stage: .queued))
            workspace.handler?(.tasks)
        }
        workspace.onPerform = { [weak workspace] action, target in
            guard let workspace, case .queue(let id) = target,
                  let index = workspace.facts.firstIndex(where: { $0.id == id }) else { return }
            switch (id, action) {
            case (cancelID, .cancel):
                workspace.facts[index].stage = .cancelling
                workspace.facts[index].phase = nil
            case (retryID, .retry):
                workspace.facts[index].stage = .translating
                workspace.facts[index].phase = .speechRecognition
            default:
                XCTFail("Unexpected side effect on a different task")
            }
            workspace.handler?(.tasks)
        }
        let first = try await waitForSnapshot { $0.isEmpty }
        XCTAssertTrue(first.isEmpty)
        let defaults = HostReprocessDefaults(choice: .init(output: .videoOnly, targetLanguage: nil),
                                            languages: [], keepsCurrentQuality: true, offersUntranslatedFile: true)
        for item in [cancelItem, retryItem] {
            workspace.reprocessDefaultsByItem[item] = defaults
            let offered = try reply(try await call(.reprocessOptions(itemID: item.uuidString)), as: RemoteReprocessOptions.self)
            XCTAssertEqual(offered.current.itemID, item.uuidString)
            XCTAssertEqual(offered.current.output, .videoOnly)
            let request = RemoteReprocessRequest(itemID: item.uuidString, output: .subtitleFile,
                                                 targetLanguage: nil, recognition: .local)
            let accepted = try reply(try await call(.reprocess(request)), as: ReprocessReply.self)
            XCTAssertEqual(accepted.itemID, item.uuidString)
            let queued = try await task(try XCTUnwrap(jobs[item])) { $0.state == .queued }
            XCTAssertEqual(queued.itemID, item.uuidString)
            XCTAssertTrue(queued.actions.contains(.cancel))
        }
        XCTAssertEqual(workspace.reprocessed.map(\.0), [cancelItem, retryItem])
        XCTAssertEqual(workspace.reprocessed.map { $0.1.recognition }, [.local, .local])

        try setStage(cancelID, .translating, phase: .speechRecognition)
        let recognizing = try await task(cancelID) { $0.state == .running && $0.stage == .recognizing }
        let cancel = RemoteRequest.control(ControlRequest(taskID: recognizing.id, action: .cancel))
        let cancelAck = try reply(try await call(cancel), as: RemoteTask.self)
        XCTAssertEqual(cancelAck.state, .running, "Control acknowledgement is the pre-action snapshot, not a terminal update.")
        _ = try await task(cancelID) { $0.state == .cancelled && $0.actions.isEmpty }
        let duplicateCancel = try await call(cancel)
        XCTAssertEqual(refused(duplicateCancel), .refused)
        try setStage(cancelID, .cancelled)
        let terminalCancel = try await task(cancelID) { $0.state == .cancelled && $0.actions.contains(.retry) }
        XCTAssertEqual(terminalCancel.actions, [.retry, .remove], "The host advertises terminal controls even though the current iPhone hides cancelled rows.")

        let oldPlan = PaidStepPlanner.Plan(steps: [.translation], service: "Synthetic previous service")
        let currentPlan = PaidStepPlanner.Plan(steps: [.translation], service: "Synthetic current service")
        try setStage(retryID, .failed("Synthetic retryable failure"), retryPlan: oldPlan)
        let failed = try await task(retryID) { $0.state == .failed && $0.paidPlan(for: .retry)?.service == oldPlan.service }
        let oldOffer = try XCTUnwrap(failed.paidPlan(for: .retry))
        try setStage(retryID, .failed("Synthetic retryable failure"), retryPlan: currentPlan)
        let badRetry = try await call(.control(.init(taskID: failed.id, confirming: oldOffer)))
        XCTAssertEqual(refused(badRetry), .needsPaidConfirmation)
        XCTAssertEqual(workspace.performed.map(\.0), [.cancel], "Neither duplicate cancel nor stale retry pays or starts work.")
        let latest = try await task(retryID) { $0.state == .failed && $0.paidPlan(for: .retry)?.service == currentPlan.service }
        let request = RemoteRequest.control(.init(taskID: latest.id, confirming: try XCTUnwrap(latest.paidPlan(for: .retry))))
        let retryAck = try reply(try await call(request), as: RemoteTask.self)
        XCTAssertEqual(retryAck.state, .failed)
        _ = try await task(retryID) { $0.state == .running && $0.stage == .recognizing }
        let duplicateRetry = try await call(request)
        XCTAssertEqual(refused(duplicateRetry), .refused)
        try setStage(retryID, .done)
        let finished = try await task(retryID) { $0.state == .done }
        XCTAssertEqual(finished.actions, [])
        XCTAssertEqual(finished.progress, 1)
        XCTAssertEqual(finished.itemID, retryItem.uuidString)
        XCTAssertEqual(snapshots.last?.first { $0.id == HostTaskRef.queue(cancelID).id }, terminalCancel,
                       "Completing the retried job must not resurrect or remove the other job.")
        XCTAssertEqual(workspace.performed.map(\.0), [.cancel, .retry])
        XCTAssertEqual(workspace.performed.map(\.1), [.queue(cancelID), .queue(retryID)])
        func history(_ id: UUID) -> [RemoteTask.State] {
            let wireID = HostTaskRef.queue(id).id
            return snapshots.compactMap { $0.first(where: { $0.id == wireID })?.state }.reduce(into: []) { states, next in
                if states.last != next { states.append(next) }
            }
        }
        XCTAssertEqual(history(cancelID), [.queued, .running, .cancelled])
        XCTAssertEqual(history(retryID), [.queued, .failed, .running, .done])
    }

    private enum C4FixtureFailure: Error { case missingReply, missingSnapshot }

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
