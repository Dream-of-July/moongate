import XCTest
@testable import MoongateRemoteCore

final class FakeSource: RemoteHostSource, @unchecked Sendable {
    var hostName = "Mac"
    var hostVersion = "test"
    var capabilities: Set<HostCapability> = Set(HostCapability.allCases)
    var paid: [AddPreview.PaidStep] = []
    var tasks: [String: RemoteTask] = [:]
    var added: [AddRequest] = []
    var addAdmissions: [AddReply.Admission]?
    var controls: [ControlRequest] = []

    func librarySnapshot() async throws -> LibrarySnapshot { LibrarySnapshot(revision: "r1", items: []) }
    func subtitles(itemID: String) async throws -> RemoteSubtitles { throw RemoteFailure(.notFound, "no") }
    func cover(itemID: String, maxPixelWidth: Int) async throws -> Data { Data([UInt8(maxPixelWidth % 256)]) }
    func file(id: String) async throws -> ServedFile {
        guard id == "f1" else { throw RemoteFailure(.notFound, "no") }
        return ServedFile(url: URL(fileURLWithPath: "/dev/null"), size: 100)
    }
    var savedSummary: RemoteSummary?
    var archiveReads = [String]()
    var beforeArchiveReply: (() async -> Void)?
    func summary(itemID: String) async throws -> RemoteSummary {
        archiveReads.append(itemID)
        await beforeArchiveReply?()
        guard let savedSummary else { throw RemoteFailure(.notFound, "No saved edition") }
        return savedSummary
    }
    var eventStream: AsyncStream<RemoteEvent>?
    func events() -> AsyncStream<RemoteEvent> { eventStream ?? AsyncStream { $0.finish() } }
    func previewAdd(_ request: AddRequest, device: PairedDevice) async throws -> AddPreview {
        AddPreview(links: request.links, paidSteps: request.targetLanguage == nil ? [] : paid, paidService: "DeepSeek")
    }
    func add(_ request: AddRequest, device: PairedDevice) async throws -> AddReply {
        added.append(request)
        return AddReply(started: request.links, admissions: addAdmissions)
    }
    func control(_ request: ControlRequest, device: PairedDevice) async throws { controls.append(request) }
    func task(id: String) async -> RemoteTask? { tasks[id] }

    /// What a new pass would pay for when it starts.
    var reprocessCost: [AddPreview.PaidStep] = []
    var reprocessService: String? = "DeepSeek"
    var reprocessed: [RemoteReprocessRequest] = []
    func reprocessOptions(itemID: String, device: PairedDevice) async throws -> RemoteReprocessOptions {
        RemoteReprocessOptions(
            current: RemoteReprocessRequest(itemID: itemID, output: .subtitleFile, targetLanguage: "zh-Hans"),
            languages: [.init(code: "zh-Hans", name: "简体中文")], resolutions: ["best"],
            keepsCurrentQuality: false, offersUntranslatedFile: false
        )
    }
    func reprocess(_ request: RemoteReprocessRequest, device: PairedDevice, approve: @escaping ReprocessApproval) async throws -> ReprocessReply {
        try approve(reprocessCost, reprocessCost.isEmpty ? nil : reprocessService)
        reprocessed.append(request)
        return ReprocessReply(itemID: request.itemID)
    }
}

final class HandlerTests: XCTestCase {
    var source: FakeSource!
    var gate: PairingGate!
    var handler: RemoteRequestHandler!

    override func setUp() {
        source = FakeSource()
        gate = PairingGate(store: MemoryDeviceStore())
        handler = RemoteRequestHandler(source: source, gate: gate)
    }

    func pairPhone() async {
        let code = gate.openWindow().code
        let reply = await handler.handle(.pair(PairRequest(code: code, deviceName: "Phone", deviceModel: "iPhone")), from: "phone")
        guard case .json = reply else { return XCTFail("pairing failed") }
    }

    func failureCode(_ reply: RemoteReply) -> RemoteFailure.Code? {
        if case let .failure(f) = reply { return f.code }
        return nil
    }

    func failureMessage(_ reply: RemoteReply) -> String? {
        if case let .failure(f) = reply { return f.message }
        return nil
    }

    func testUnpairedDeviceGetsOnlyHelloAndPair() async throws {
        guard case let .json(data) = await handler.handle(.hello(Hello(appVersion: "1", deviceName: "x", deviceModel: "y", decoders: [])), from: "stranger") else {
            return XCTFail("hello must answer")
        }
        XCTAssertFalse(try RemoteJSON.decoder.decode(HelloReply.self, from: data).paired)
        for r: RemoteRequest in [.library, .subscribe, .summary(itemID: "i"), .read(fileID: "f1", offset: 0, length: 1), .cover(itemID: "i", maxPixelWidth: 100)] {
            let code = failureCode(await handler.handle(r, from: "stranger"))
            XCTAssertEqual(code, .notPaired, "\(r)")
        }
    }

    func testPairedDeviceReadsClampedRanges() async {
        await pairPhone()
        guard case let .file(_, offset, length) = await handler.handle(.read(fileID: "f1", offset: 90, length: 50), from: "phone") else {
            return XCTFail("read")
        }
        XCTAssertEqual(offset, 90)
        XCTAssertEqual(length, 10)
        let past = failureCode(await handler.handle(.read(fileID: "f1", offset: 101, length: 1), from: "phone"))
        XCTAssertEqual(past, .outOfRange)
        let negative = failureCode(await handler.handle(.read(fileID: "f1", offset: -1, length: 1), from: "phone"))
        XCTAssertEqual(negative, .badRequest)
        let missing = failureCode(await handler.handle(.read(fileID: "../../etc/passwd", offset: 0, length: 1), from: "phone"))
        XCTAssertEqual(missing, .notFound)
    }

    func testSummaryRequiresCapabilityAndValidItem() async throws {
        await pairPhone()
        let request = RemoteRequest.summary(itemID: "i")
        XCTAssertEqual(try RemoteJSON.decoder.decode(RemoteRequest.self, from: RemoteJSON.encoder.encode(request)), request)
        let invalid = await handler.handle(.summary(itemID: ""), from: "phone")
        XCTAssertEqual(failureCode(invalid), .badRequest)
        source.capabilities.remove(.summary)
        let unsupported = await handler.handle(request, from: "phone")
        XCTAssertEqual(failureCode(unsupported), .unsupported)
    }

    func testBeta4OnlyPairsCanReadASavedEditionAndNoMinutesOperationIsEnabled() async throws {
        source.capabilities = BetaFeatures.capabilities
        XCTAssertFalse(BetaFeatures.videoSummary)
        XCTAssertTrue(source.capabilities.contains(.summary))
        XCTAssertFalse(BetaFeatures.expectedCapabilities.contains(.summary))
        XCTAssertFalse(source.capabilities.contains(.minutes))
        let saved = RemoteSummary(cueCount: 2, overview: "Existing edition", relations: [], chapters: [])
        source.savedSummary = saved
        let blocked = await handler.handle(.summary(itemID: "fixture"), from: "other")
        XCTAssertEqual(failureCode(blocked), .notPaired)
        XCTAssertEqual(source.archiveReads, [])
        await pairPhone()
        guard case let .json(bytes) = await handler.handle(.summary(itemID: "fixture"), from: "phone") else {
            return XCTFail("A paired phone could not read the saved edition")
        }
        XCTAssertEqual(try RemoteJSON.decoder.decode(RemoteSummary.self, from: bytes), saved)
        for action in [SummaryAction.inspect, .generate(offer: UUID()), .progress(job: UUID()),
                       .receive(revision: "test", text: saved)] {
            let blocked = await handler.handle(.minutes(itemID: "fixture", action: action), from: "phone")
            XCTAssertEqual(failureCode(blocked), .unsupported)
        }
        XCTAssertEqual(source.archiveReads, ["fixture"])
    }

    func testSavedSummaryDoesNotReturnAfterPairingIsRemovedDuringRead() async {
        source.capabilities = BetaFeatures.capabilities
        source.savedSummary = RemoteSummary(cueCount: 2, overview: "Saved fixture", relations: [], chapters: [])
        await pairPhone()
        source.beforeArchiveReply = { [gate] in
            if let gate { gate.forget("phone") }
        }
        let reply = await handler.handle(.summary(itemID: "fixture"), from: "phone")
        XCTAssertEqual(source.archiveReads, ["fixture"])
        XCTAssertEqual(failureCode(reply), .notPaired)
    }

    func testStockSummaryFrameCapReturnsTypedArchiveSizeFailure() async throws {
        let overview = String(repeating: "a", count: RemoteProtocol.maxFrameBytes)
        source.savedSummary = RemoteSummary(cueCount: 1, overview: overview, relations: [], chapters: [])
        await pairPhone()
        let reply = await handler.handle(.summary(itemID: "fixture"), from: "phone")
        guard case let .failure(error) = reply else { return XCTFail("Oversized archive must not return JSON") }
        XCTAssertEqual(error.code, .outOfRange)
        let decoded = try RemoteJSON.decoder.decode(RemoteFailure.self, from: RemoteJSON.encoder.encode(error))
        XCTAssertEqual(decoded.code, .outOfRange)
        XCTAssertEqual(source.archiveReads, ["fixture"])
    }

    func testMissingCapabilityIsUnsupported() async {
        await pairPhone()
        source.capabilities = [.library]
        let code = failureCode(await handler.handle(.add(AddRequest(links: ["https://a.com/v"], output: .videoOnly, targetLanguage: nil)), from: "phone"))
        XCTAssertEqual(code, .unsupported)
    }

    func testAddExtrasAreIndependentAndNeverAuthorizeAnOmittedStep() throws {
        let all: [AddPreview.PaidStep] = [.translation, .screenText, .glosses]
        let original = AddRequest(links: ["a", "b"], output: .subtitleFile, targetLanguage: "zh-Hans", screenText: true, glosses: true)
        for screen in [true, false] {
            for notes in [true, false] {
                var omitted: Set<AddPreview.PaidStep> = [.translation]
                if !screen { omitted.insert(.screenText) }
                if !notes { omitted.insert(.glosses) }
                let selected = original.confirming(all, service: "DeepSeek", excluding: omitted)
                let wire = try JSONDecoder().decode(AddRequest.self, from: JSONEncoder().encode(selected))
                XCTAssertEqual(wire.links, original.links)
                XCTAssertEqual(wire.targetLanguage, "zh-Hans")
                XCTAssertEqual(wire.screenText, screen)
                XCTAssertEqual(wire.glosses, notes)
                XCTAssertEqual(wire.confirmedPaidSteps, all.filter { $0 == .translation || !omitted.contains($0) })
                XCTAssertEqual(wire.covers(AddPreview(links: wire.links, paidSteps: all, paidService: "DeepSeek")), screen && notes)
                XCTAssertFalse(wire.covers(AddPreview(links: wire.links, paidSteps: [.translation], paidService: "Other")))
            }
        }
        let none = original.confirming([.screenText, .glosses], service: "DeepSeek", excluding: [.screenText, .glosses])
        XCTAssertFalse(none.paidStepsConfirmed)
        XCTAssertNil(none.confirmedPaidService)
        XCTAssertFalse(none.covers(AddPreview(links: none.links, paidSteps: [.translation])))
    }

    func testPaidAddNeedsExplicitConfirmation() async {
        await pairPhone()
        source.paid = [.translation]
        let request = AddRequest(links: [" https://youtu.be/x ", "https://youtu.be/x", "ftp://no", "javascript:alert(1)"], output: .burnIn, targetLanguage: "zh-Hans")
        let refused = failureCode(await handler.handle(.add(request), from: "phone"))
        XCTAssertEqual(refused, .needsPaidConfirmation)
        XCTAssertTrue(source.added.isEmpty)

        var flagOnly = request
        flagOnly.paidStepsConfirmed = true
        let unnamed = await handler.handle(.add(flagOnly), from: "phone")
        // A yes that names nothing comes from a phone app older than named
        // steps: asking it again would loop, so it is told to update.
        XCTAssertEqual(failureCode(unnamed), .refused, "the confirmed steps must be named")
        XCTAssertEqual(failureMessage(unnamed), RemoteRequestHandler.phoneTooOld.message)
        XCTAssertTrue(source.added.isEmpty)

        var confirmed = flagOnly
        confirmed.confirmedPaidSteps = [.translation]
        confirmed.confirmedPaidService = "DeepSeek"
        guard case .json = await handler.handle(.add(confirmed), from: "phone") else { return XCTFail("add") }
        XCTAssertEqual(source.added.first?.links, ["https://youtu.be/x"])
    }

    func testFreeAddNeedsNoConfirmation() async {
        await pairPhone()
        source.paid = [.translation]
        guard case .json = await handler.handle(.add(AddRequest(links: ["https://youtu.be/x"], output: .videoOnly, targetLanguage: nil)), from: "phone") else {
            return XCTFail("add")
        }
        XCTAssertEqual(source.added.count, 1)
    }

    func testMixedAddKeepsRejectedInputAndExactAdmissionsWithoutAnotherQueueCall() async throws {
        await pairPhone()
        let queued = "https://example.com/Queued", fresh = "https://example.com/queued", invalid = "ftp://example.com/no"
        source.addAdmissions = [.init(link: queued, disposition: .alreadyQueued), .init(link: fresh, disposition: .added)]
        let request = AddRequest(links: [queued, invalid, fresh, " \(queued) "], output: .videoOnly, targetLanguage: nil)
        guard case let .json(previewData) = await handler.handle(.previewAdd(request), from: "phone") else { return XCTFail("preview") }
        let preview = try RemoteJSON.decoder.decode(AddPreview.self, from: previewData)
        XCTAssertEqual(preview.links, [queued, fresh])
        XCTAssertEqual(preview.rejected.map(\.link), [invalid])
        XCTAssertTrue(source.added.isEmpty)
        guard case let .json(data) = await handler.handle(.add(request), from: "phone") else { return XCTFail("add") }
        let reply = try RemoteJSON.decoder.decode(AddReply.self, from: data)
        XCTAssertEqual(reply.outcome(for: queued), .admitted(.alreadyQueued))
        XCTAssertEqual(reply.outcome(for: fresh), .admitted(.added))
        XCTAssertEqual(reply.outcome(for: invalid), .rejected("不是可添加的网页链接"))
        XCTAssertFalse(reply.confirmedWholeSubmission([queued, fresh, invalid]))
        XCTAssertEqual(source.added.map(\.links), [[queued, fresh]])
    }

    func testResumeNeverApprovesPayment() async {
        await pairPhone()
        source.tasks["t"] = RemoteTask(id: "t", title: "v", state: .waiting, stage: .needsAttention, attention: .paidConfirmation, actions: [.resume, .retry, .confirmPaid, .cancel])
        for action in [RemoteTask.Action.resume, .retry] {
            let code = failureCode(await handler.handle(.control(ControlRequest(taskID: "t", action: action)), from: "phone"))
            XCTAssertEqual(code, .needsPaidConfirmation)
        }
        XCTAssertTrue(source.controls.isEmpty)
        guard case .json = await handler.handle(.control(ControlRequest(taskID: "t", action: .confirmPaid)), from: "phone") else {
            return XCTFail("confirm")
        }
        XCTAssertEqual(source.controls.map(\.action), [.confirmPaid])
    }

    func testConfirmPaidOnlyWhenAsked() async {
        await pairPhone()
        source.tasks["t"] = RemoteTask(id: "t", title: "v", state: .running, stage: .downloading, actions: [.pause, .cancel, .confirmPaid])
        let code = failureCode(await handler.handle(.control(ControlRequest(taskID: "t", action: .confirmPaid)), from: "phone"))
        XCTAssertEqual(code, .refused)
        let notOffered = failureCode(await handler.handle(.control(ControlRequest(taskID: "t", action: .retry)), from: "phone"))
        XCTAssertEqual(notOffered, .refused)
    }

    func testPaidRetryNeedsExplicitYes() async {
        await pairPhone()
        source.tasks["t"] = RemoteTask(id: "t", title: "v", state: .failed, stage: .failed, actions: [.retry, .cancel], paidActions: [.retry])
        let code = failureCode(await handler.handle(.control(ControlRequest(taskID: "t", action: .retry)), from: "phone"))
        XCTAssertEqual(code, .needsPaidConfirmation)
        XCTAssertTrue(source.controls.isEmpty)
        guard case .json = await handler.handle(.control(ControlRequest(taskID: "t", action: .retry, paidStepsConfirmed: true)), from: "phone") else {
            return XCTFail("confirmed retry")
        }
        // A free action on the same task needs no flag.
        guard case .json = await handler.handle(.control(ControlRequest(taskID: "t", action: .cancel)), from: "phone") else {
            return XCTFail("cancel")
        }
        XCTAssertEqual(source.controls.map(\.action), [.retry, .cancel])
    }

    func testPaidAddRefusedWhenStepsGrewAfterConfirmation() async {
        await pairPhone()
        source.paid = [.translation, .cloudRecognition]
        let request = AddRequest(links: ["https://example.com/v"], output: .subtitleFile, targetLanguage: "zh-Hans",
                                 paidStepsConfirmed: true, confirmedPaidSteps: [.translation], confirmedPaidService: "DeepSeek")
        let grown = failureCode(await handler.handle(.add(request), from: "phone"))
        XCTAssertEqual(grown, .needsPaidConfirmation)
        var all = request
        all.confirmedPaidSteps = [.translation, .cloudRecognition]
        all.confirmedPaidService = "DeepSeek"
        guard case .json = await handler.handle(.add(all), from: "phone") else { return XCTFail("confirmed add") }
    }

    func testAPaidRetryMustCoverThePlanTheTaskShows() async {
        await pairPhone()
        let plan = RemoteTask.PaidPlan(action: .retry, steps: [.translation], service: "DeepSeek")
        source.tasks["t"] = RemoteTask(id: "t", title: "v", state: .failed, stage: .failed, actions: [.retry], paidActions: [.retry], paidPlans: [plan])
        let otherService = ControlRequest(taskID: "t", action: .retry, paidStepsConfirmed: true, confirmedPaidSteps: [.translation], confirmedPaidService: "OpenAI")
        let refused = failureCode(await handler.handle(.control(otherService), from: "phone"))
        XCTAssertEqual(refused, .needsPaidConfirmation)
        guard case .json = await handler.handle(.control(ControlRequest(taskID: "t", confirming: plan)), from: "phone") else { return XCTFail("confirmed") }
        XCTAssertEqual(source.controls.last?.confirmedPaidService, "DeepSeek")
    }

    func testConfirmPaidMustCoverThePlanTheTaskShowsNow() async {
        await pairPhone()
        let shown = RemoteTask.PaidPlan(action: .confirmPaid, steps: [.translation], service: "DeepSeek")
        // The Mac switched service and added glosses after the phone showed its card.
        let now = RemoteTask.PaidPlan(action: .confirmPaid, steps: [.translation, .glosses], service: "OpenAI")
        source.tasks["t"] = RemoteTask(id: "t", title: "v", state: .waiting, stage: .needsAttention, attention: .paidConfirmation,
                                       actions: [.confirmPaid, .cancel], paidPlans: [now])
        let stale = failureCode(await handler.handle(.control(ControlRequest(taskID: "t", confirming: shown)), from: "phone"))
        XCTAssertEqual(stale, .needsPaidConfirmation)
        let bare = failureCode(await handler.handle(.control(ControlRequest(taskID: "t", action: .confirmPaid, paidStepsConfirmed: true)), from: "phone"))
        XCTAssertEqual(bare, .refused, "a yes that names no steps is from an old phone")
        XCTAssertTrue(source.controls.isEmpty)
        guard case .json = await handler.handle(.control(ControlRequest(taskID: "t", confirming: now)), from: "phone") else {
            return XCTFail("confirm the current plan")
        }
        XCTAssertEqual(source.controls.map(\.action), [.confirmPaid])
    }

    func testPaidAddWithAnotherServiceIsAskedAgain() async {
        await pairPhone()
        source.paid = [.translation]
        let request = AddRequest(links: ["https://example.com/v"], output: .subtitleFile, targetLanguage: "zh-Hans",
                                 paidStepsConfirmed: true, confirmedPaidSteps: [.translation], confirmedPaidService: "OpenAI")
        let refused = failureCode(await handler.handle(.add(request), from: "phone"))
        XCTAssertEqual(refused, .needsPaidConfirmation)
    }

    func testConcurrentControlsAreScopedToHostAndTask() {
        var flights = RemoteControlFlights()
        XCTAssertTrue(flights.begin(host: "A", task: "one"))
        XCTAssertFalse(flights.begin(host: "A", task: "one"))
        XCTAssertTrue(flights.begin(host: "A", task: "two"))
        XCTAssertTrue(flights.begin(host: "B", task: "one"))
        flights.end(host: "A", task: "one")
        XCTAssertTrue(flights.begin(host: "A", task: "one"))
        XCTAssertFalse(flights.begin(host: "B", task: "one"))
    }

    func testRetiredPhoneConnectAttemptCannotDropOrForgetTheCurrentLink() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: companion.appendingPathComponent(
            "iOS/MoongateCompanion/Model/AppModel.swift"
        ), encoding: .utf8)
        let attempt = try XCTUnwrap(source.range(of: "private func attempt(quietly: Bool)"))
        let body = source[attempt.upperBound...]
        let adopt = try XCTUnwrap(body.range(of: "private func adopt("))
        let section = body[..<adopt.lowerBound]
        let identity = "guard attemptInFlight == id, !Task.isCancelled else"
        XCTAssertEqual(section.components(separatedBy: identity).count, 3)
        let error = try XCTUnwrap(section.range(of: "} catch is CancellationError {"))
        let errorPath = section[error.upperBound...]
        let guardRange = try XCTUnwrap(errorPath.range(of: identity))
        let forget = try XCTUnwrap(errorPath.range(of: "forgetLocally(becauseMacForgot: true)"))
        let drop = try XCTUnwrap(errorPath.range(of: "dropConnection(reason: Self.describe(error))"))
        XCTAssertLessThan(guardRange.lowerBound, forget.lowerBound)
        XCTAssertLessThan(guardRange.lowerBound, drop.lowerBound)
        XCTAssertTrue(errorPath.contains("failure.code == .notPaired"))
    }

    func testPhoneTasksCannotUseRetiredOrUnreadySubscriptions() throws {
        let source = try siblingSwiftSource("iOS/MoongateCompanion/Model/AppModel.swift")
        let openLoop = try XCTUnwrap(source.range(of: "for try await event in client.events() {"))
        let eventLoop = source[openLoop.upperBound...]
        let dispatch = try XCTUnwrap(eventLoop.range(of: "switch event"))
        XCTAssertTrue(eventLoop[..<dispatch.lowerBound].contains(
            "guard !Task.isCancelled, self.client === client else { return }"
        ))
        let greeting = try XCTUnwrap(eventLoop.range(of: "case let .tasks(list):"))
        let closing = try XCTUnwrap(eventLoop.range(of: "case .closing:"))
        let accepted = eventLoop[greeting.upperBound..<closing.lowerBound]
        XCTAssertTrue(accepted.contains("taskSnapshotClient = client"))
        XCTAssertTrue(accepted.contains("taskGreetingDeadline?.cancel()"))
        XCTAssertTrue(accepted.contains("tasks = list"))

        let action = try XCTUnwrap(source.range(of: "func control(_ task: RemoteTask,"))
        let tail = source[action.upperBound...]
        let flight = try XCTUnwrap(tail.range(of: "controlFlights.begin(host: client.hostID, task: task.id)"))
        XCTAssertTrue(tail[..<flight.lowerBound].contains("guard taskSnapshotClient === client else"))
        XCTAssertTrue(tail[flight.upperBound...].contains("defer { controlFlights.end(host: client.hostID, task: task.id) }"))
    }

    func testPhoneTaskGreetingRetriesTheReadOnlyFeedOnceAndOffersReconnect() throws {
        let source = try siblingSwiftSource("iOS/MoongateCompanion/Model/AppModel.swift")
        let wait = try XCTUnwrap(source.range(of: "taskGreetingDeadline = Task {"))
        let rest = source[wait.upperBound...]
        let manual = try XCTUnwrap(rest.range(of: "func reconnectTaskFeed()"))
        let watchdog = rest[..<manual.lowerBound]
        XCTAssertTrue(watchdog.contains("Task.sleep(for: Self.taskGreetingWait)"))
        XCTAssertTrue(watchdog.contains("guard !Task.isCancelled, self.client === client, taskFeed == .syncing else { return }"))
        XCTAssertTrue(watchdog.contains("if retryingGreeting {"))
        XCTAssertTrue(watchdog.contains("taskFeed = .needsReconnect"))
        XCTAssertEqual(watchdog.components(separatedBy: "startEvents(client, retryingGreeting: true)").count, 2)
        XCTAssertFalse(watchdog.contains("dropConnection("))
        XCTAssertFalse(watchdog.contains("client.control("))

        let activity = try siblingSwiftSource("iOS/MoongateCompanion/Views/Activity.swift")
        XCTAssertTrue(activity.contains("Button(\"重新连接 Mac\") { model.reconnectTaskFeed() }"))
        XCTAssertTrue(activity.contains(".accessibilityValue(model.taskFeed == .needsReconnect ? taskFeedInterrupted : status)"))
        let toolbar = try siblingSwiftSource("iOS/MoongateCompanion/Views/MainTabs.swift")
        XCTAssertTrue(toolbar.contains(
            "if model.leadTask != nil || model.saver.isCopying || SpeechJobs.shared.visible || model.videoImport.visible ||\n                    model.taskFeed == .needsReconnect {"
        ), "only a terminal greeting failure may show Tasks without an existing local or Mac task")
        let transport = try siblingSwiftSource("Sources/MoongateRemoteKit/RemoteClient.swift")
        let open = try XCTUnwrap(transport.range(of: "let reader = try await self.open(.subscribe)"))
        let subscription = transport[open.upperBound...]
        let end = try XCTUnwrap(subscription.range(of: "continuation.onTermination"))
        XCTAssertTrue(subscription[..<end.lowerBound].contains("withTaskCancellationHandler"))
        XCTAssertTrue(subscription[..<end.lowerBound].contains("Task { await reader.stop() }"))
    }

    func testPhoneTasksRechecksLocalDismissalAfterDelayedEmptyGreeting() throws {
        let activity = try siblingSwiftSource("iOS/MoongateCompanion/Views/Activity.swift")
        XCTAssertTrue(activity.contains("switch model.taskFeed {"))
        XCTAssertTrue(activity.contains("case .syncing: return .syncing"))
        XCTAssertTrue(activity.contains("case .needsReconnect: return .needsReconnect"))
        XCTAssertTrue(activity.contains("case .current: return .current"))
        XCTAssertTrue(activity.contains("PhoneTaskPanelPresentation(mac: macQueue,"))
        XCTAssertTrue(activity.contains("hasLocalWork: SpeechJobs.shared.visible || model.saver.isCopying || model.videoImport.visible,"))
        XCTAssertTrue(activity.contains("hasMacRows: !model.openTasks.isEmpty"))
        let observation = try XCTUnwrap(activity.range(of: ".onChange(of: presentation, initial: true)"))
        let remainder = activity[observation.upperBound...]
        let disappear = try XCTUnwrap(remainder.range(of: ".onDisappear"))
        let callback = remainder[..<disappear.lowerBound].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(callback.contains(
            "if state.hasLocalWork { showedLocal = true waitingOnLocalFinish = true } else if waitingOnLocalFinish { " +
            "switch state.afterLocalWork { case .waitForConfirmation: break case .stayOpen:"
        ))
        XCTAssertTrue(callback.contains(
            "waitingOnLocalFinish = false case .dismiss: waitingOnLocalFinish = false dismiss()"
        ))
        XCTAssertEqual(callback.components(separatedBy: "dismiss()").count, 2,
                       "a delayed empty greeting may close only a sheet that showed local work")

        func finish(_ mac: PhoneTaskPanelPresentation.MacQueue, rows: Bool) -> PhoneTaskPanelPresentation.AfterLocalWork {
            PhoneTaskPanelPresentation(mac: mac, hasLocalWork: false, hasMacRows: rows).afterLocalWork
        }
        XCTAssertEqual(finish(.syncing, rows: false), .waitForConfirmation)
        XCTAssertEqual(finish(.needsReconnect, rows: false), .waitForConfirmation)
        XCTAssertEqual(finish(.current, rows: true), .stayOpen)
        XCTAssertEqual(finish(.current, rows: false), .dismiss)
    }

    private func siblingSwiftSource(_ path: String) throws -> String {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: companion.appendingPathComponent(path), encoding: .utf8)
    }

    func testOldControlJSONDecodesWithoutPaidFlag() throws {
        let data = Data(#"{"taskID":"t","action":"pause"}"#.utf8)
        let request = try RemoteJSON.decoder.decode(ControlRequest.self, from: data)
        XCTAssertFalse(request.paidStepsConfirmed)
    }

    func testEventsStopForAPhoneRemovedAfterItSubscribed() async {
        await pairPhone()
        let (upstream, feed) = AsyncStream<RemoteEvent>.makeStream()
        source.eventStream = upstream
        guard case let .events(events) = await handler.handle(.subscribe, from: "phone") else { return XCTFail("subscribe") }
        var iterator = events.makeAsyncIterator()
        feed.yield(.library(revision: "r1"))
        let first = await iterator.next()
        XCTAssertEqual(first, .library(revision: "r1"))
        gate.forget("phone")
        feed.yield(.library(revision: "r2"))
        let after = await iterator.next()
        XCTAssertNil(after, "the removed phone hears nothing more")
    }

    func testUnpairForgetsDevice() async {
        await pairPhone()
        _ = await handler.handle(.unpair, from: "phone")
        let code = failureCode(await handler.handle(.library, from: "phone"))
        XCTAssertEqual(code, .notPaired)
    }
}
