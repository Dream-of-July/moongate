import XCTest
@testable import MoongateRemoteCore

/// 重新处理 and 存到手机: the messages, what each side tells the other, and
/// the paid yes.
final class ReprocessProtocolTests: XCTestCase {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try RemoteJSON.decoder.decode(type, from: Data(json.utf8))
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try RemoteJSON.decoder.decode(T.self, from: RemoteJSON.encoder.encode(value))
    }

    func testTheNewRequestsRoundTrip() throws {
        let request = RemoteReprocessRequest(
            itemID: "i", output: .burnIn, targetLanguage: "en", resolution: "1080p", format: .mp4H265,
            subtitleStyle: .translationOnly, recognition: .cloud
        ).confirming(steps: [.translation, .cloudRecognition], service: "OpenAI、DeepSeek")
        for r: RemoteRequest in [.reprocessOptions(itemID: "i"), .reprocess(request)] {
            XCTAssertEqual(try roundTrip(r), r)
        }
    }

    func testAReprocessRequestReadsWhatItDoesNotKnowAsKeep() throws {
        let request = try decode(RemoteReprocessRequest.self, """
        {"itemID":"i","output":"subtitleFile","targetLanguage":"zh-Hans","format":"av2","subtitleStyle":"karaoke","recognition":"psychic"}
        """)
        XCTAssertEqual(request, RemoteReprocessRequest(itemID: "i", output: .subtitleFile, targetLanguage: "zh-Hans"))
        XCTAssertFalse(request.paidStepsConfirmed)
        XCTAssertEqual(request.confirmedPaidSteps, [])
    }

    func testOptionsLeaveOutFormatsThePhoneCannotName() throws {
        let options = try decode(RemoteReprocessOptions.self, """
        {"current":{"itemID":"i","output":"videoOnly"},"formats":["automatic","av2","mkv"]}
        """)
        XCTAssertEqual(options.formats, [.automatic, .mkv])
        XCTAssertEqual(options.languages, [])
        XCTAssertFalse(options.keepsCurrentQuality)
        XCTAssertFalse(options.offersUntranslatedFile)
    }

    func testChoicesDropThePaidYes() {
        let confirmed = RemoteReprocessRequest(itemID: "i", output: .subtitleFile, targetLanguage: "en")
            .confirming(steps: [.translation], service: "DeepSeek")
        XCTAssertTrue(confirmed.paidStepsConfirmed)
        XCTAssertEqual(confirmed.choices, RemoteReprocessRequest(itemID: "i", output: .subtitleFile, targetLanguage: "en"))
    }

    func testAnItemFromAnOlderMacSaysNothingAboutReprocessing() throws {
        let item = try decode(RemoteItem.self, #"{"id":"i","title":"t","addedAt":1,"updatedAt":2,"isPinned":false,"tags":[],"state":"ready","files":[],"subtitleTracks":[],"hasScreenText":false}"#)
        XCTAssertNil(item.canReprocess)
        var flagged = item
        flagged.canReprocess = true
        XCTAssertEqual(try roundTrip(flagged).canReprocess, true)
    }

    func testAFailureCarriesThePaidStepsAndOldFailuresStillRead() throws {
        let failure = RemoteFailure(.needsPaidConfirmation, "m", paidSteps: [.cloudRecognition, .translation], paidService: "Groq、DeepSeek")
        XCTAssertEqual(try roundTrip(ReplyHeader.failed(failure)).failure, failure)
        let old = try decode(ReplyHeader.self, #"{"ok":false,"failure":{"code":"refused","message":"no"}}"#)
        XCTAssertEqual(old.failure, RemoteFailure(.refused, "no"))
        XCTAssertNil(old.failure?.paidSteps)
    }

    func testAHelloFromAnOlderPhoneReads() throws {
        let hello = try decode(Hello.self, #"{"protocolVersion":1,"appVersion":"1","deviceName":"n","deviceModel":"m","decoders":[]}"#)
        XCTAssertNil(hello.knownCapabilities)
        XCTAssertEqual(hello.understood(Set(HostCapability.allCases)), HostCapability.firstRelease)
    }

    func testANewPhoneSaysWhatItKnows() throws {
        let hello = Hello(appVersion: "1", deviceName: "n", deviceModel: "m", decoders: [])
        XCTAssertEqual(try roundTrip(hello).knownCapabilities, HostCapability.allCases.map(\.rawValue))
        XCTAssertEqual(hello.understood(Set(HostCapability.allCases)), Set(HostCapability.allCases))
        // A newer phone may know names this Mac does not.
        var newer = hello
        newer.knownCapabilities = ["library", "reprocess", "teleport"]
        XCTAssertEqual(newer.understood(Set(HostCapability.allCases)), [.library, .reprocess])
    }

    func testAReplyNamingSomethingNewStillReads() throws {
        let reply = try decode(HelloReply.self, #"{"protocolVersion":1,"hostName":"Mac","hostVersion":"1","capabilities":["library","teleport","reprocess"],"paired":true}"#)
        XCTAssertEqual(reply.capabilities, [.library, .reprocess])
        let full = HelloReply(hostName: "Mac", hostVersion: "1", capabilities: Set(HostCapability.allCases), paired: false)
        XCTAssertEqual(try roundTrip(full), full)
    }

    func testEveryReprocessChoiceHasAName() {
        let names = RemoteReprocessRequest.Format.allCases.map(RemoteWording.formatName)
            + RemoteReprocessRequest.Style.allCases.map(RemoteWording.styleName)
            + RemoteReprocessRequest.Recognition.allCases.map(RemoteWording.recognitionName)
        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertEqual(RemoteWording.styleName(.translationOnly), "只有译文")
        XCTAssertEqual(RemoteWording.recognitionName(.cloud), "云端识别")
    }

    func testTheFirstPhoneKnowsOnlyTheOriginalCapabilities() {
        XCTAssertEqual(HostCapability.firstRelease, [.library, .subtitles, .covers, .events, .add, .control])
        XCTAssertEqual(Set(HostCapability.allCases).subtracting(HostCapability.firstRelease), [.reprocess, .summary, .minutes, .removeItem, .upload])
    }
}

final class ReprocessHandlerTests: XCTestCase {
    var source: FakeSource!
    var gate: PairingGate!
    var handler: RemoteRequestHandler!

    override func setUp() async throws {
        source = FakeSource()
        gate = PairingGate(store: MemoryDeviceStore())
        handler = RemoteRequestHandler(source: source, gate: gate)
        let code = gate.openWindow().code
        _ = await handler.handle(.pair(PairRequest(code: code, deviceName: "Phone", deviceModel: "iPhone")), from: "phone")
    }

    private let request = RemoteReprocessRequest(itemID: "i", output: .subtitleFile, targetLanguage: "en")

    private func failure(_ reply: RemoteReply) -> RemoteFailure? {
        if case let .failure(f) = reply { return f }
        return nil
    }

    private func helloCapabilities(_ hello: Hello) async throws -> Set<HostCapability> {
        guard case let .json(data) = await handler.handle(.hello(hello), from: "phone") else {
            XCTFail("hello must answer")
            return []
        }
        // Read the way the first phone app read it: every name must be one it knows.
        let names = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])["capabilities"] as? [String]
        return Set(try XCTUnwrap(names).map { try XCTUnwrap(HostCapability(rawValue: $0)) })
    }

    func testAnOlderPhoneIsNotToldAboutReprocessing() async throws {
        let old = Hello(appVersion: "1", deviceName: "n", deviceModel: "m", decoders: [], knownCapabilities: nil)
        let told = try await helloCapabilities(old)
        XCTAssertEqual(told, HostCapability.firstRelease)
        XCTAssertFalse(told.contains(.reprocess))
        let current = Hello(appVersion: "1", deviceName: "n", deviceModel: "m", decoders: [])
        let toldNow = try await helloCapabilities(current)
        XCTAssertTrue(toldNow.contains(.reprocess))
    }

    func testAMacWithoutReprocessingSaysUnsupported() async {
        source.capabilities = HostCapability.firstRelease
        for r: RemoteRequest in [.reprocessOptions(itemID: "i"), .reprocess(request)] {
            let refused = failure(await handler.handle(r, from: "phone"))
            XCTAssertEqual(refused?.code, .unsupported, "\(r)")
        }
        XCTAssertEqual(source.reprocessed, [])
    }

    func testAPaidPassNeedsTheExplicitYesAndNamesTheSteps() async throws {
        source.reprocessCost = [.translation]
        let first = failure(await handler.handle(.reprocess(request), from: "phone"))
        let asked = try XCTUnwrap(first)
        XCTAssertEqual(asked.code, .needsPaidConfirmation)
        XCTAssertEqual(asked.paidSteps, [.translation])
        XCTAssertEqual(asked.paidService, "DeepSeek")
        XCTAssertEqual(source.reprocessed, [])

        // A yes without naming the steps is not a yes.
        var bare = request
        bare.paidStepsConfirmed = true
        let bareReply = failure(await handler.handle(.reprocess(bare), from: "phone"))
        XCTAssertEqual(bareReply?.code, .needsPaidConfirmation)

        let confirmed = request.confirming(steps: asked.paidSteps ?? [], service: asked.paidService)
        guard case let .json(data) = await handler.handle(.reprocess(confirmed), from: "phone") else {
            return XCTFail("a confirmed pass starts")
        }
        XCTAssertEqual(try RemoteJSON.decoder.decode(ReprocessReply.self, from: data), ReprocessReply(itemID: "i"))
        XCTAssertEqual(source.reprocessed, [confirmed])
    }

    func testAYesToFewerStepsOrAnotherServiceIsAskedAgain() async throws {
        source.reprocessCost = [.cloudRecognition, .translation]
        let fewer = request.confirming(steps: [.translation], service: "DeepSeek")
        let fewerReply = failure(await handler.handle(.reprocess(fewer), from: "phone"))
        let grew = try XCTUnwrap(fewerReply)
        XCTAssertEqual(grew.code, .needsPaidConfirmation)
        XCTAssertEqual(grew.message, "会产生费用的步骤变了，请在手机上重新确认")
        XCTAssertEqual(grew.paidSteps, [.cloudRecognition, .translation])

        source.reprocessService = "OpenAI"
        let otherService = request.confirming(steps: [.cloudRecognition, .translation], service: "DeepSeek")
        let serviceReply = failure(await handler.handle(.reprocess(otherService), from: "phone"))
        XCTAssertEqual(serviceReply?.code, .needsPaidConfirmation)
        XCTAssertEqual(serviceReply?.message, "用到的服务换了，请在手机上重新确认")
        XCTAssertEqual(serviceReply?.paidService, "OpenAI")
        XCTAssertEqual(source.reprocessed, [])
    }

    func testAFreePassNeedsNoYes() async {
        guard case .json = await handler.handle(.reprocess(request), from: "phone") else {
            return XCTFail("a free pass starts")
        }
        XCTAssertEqual(source.reprocessed, [request])
    }

    func testAnEmptyItemIsABadRequest() async {
        let empty = RemoteReprocessRequest(itemID: "", output: .videoOnly, targetLanguage: nil)
        let pass = failure(await handler.handle(.reprocess(empty), from: "phone"))
        let options = failure(await handler.handle(.reprocessOptions(itemID: ""), from: "phone"))
        XCTAssertEqual(pass?.code, .badRequest)
        XCTAssertEqual(options?.code, .badRequest)
    }

    func testAStrangerCannotReprocess() async {
        let stranger = failure(await handler.handle(.reprocess(request), from: "stranger"))
        XCTAssertEqual(stranger?.code, .notPaired)
    }
}

final class SaveToPhoneTests: XCTestCase {
    @MainActor
    func testRetiredSaveLinkWatcherCannotFailTheNextSamePairSave() async throws {
        // Cancellation during the wait, normal completion after cancellation,
        // and a late callback whose owner was retired before its Task ended.
        for (cancelTask, waitThrows) in [(true, true), (true, false), (false, false)] {
            let polls = ControlledLinkPoll(), link = LinkObservation()
            let owner = link.watchID
            let watcher = Task { @MainActor in
                defer { polls.done = true }
                await SaveToPhone.watchLink(waitForPoll: polls.wait, ownsWatch: { link.isCurrent(owner) },
                                            isOnline: link.isOnline, onLost: link.stop)
            }
            defer { watcher.cancel(); polls.release(.failure(CancellationError())) }
            try await polls.waitUntilArmed()
            let previousOwnerReads = link.ownerReads
            if cancelTask { watcher.cancel() }
            link.watchID = UUID()
            link.currentSave = "replacement on the same pair"
            link.online = false  // Transient route disruption, not the old watcher's decision.
            polls.release(waitThrows ? .failure(CancellationError()) : .success(()))
            try await polls.waitUntilDone()
            await watcher.value
            XCTAssertEqual(link.ownerReads - previousOwnerReads, cancelTask ? 0 : 1)
            XCTAssertEqual(link.statusReads, 0, "A retired watcher must not sample the replacement's link.")
            XCTAssertEqual(link.stopped, [], "Do not stop or clean up a newer attempt.")
        }
    }

    @MainActor
    func testCurrentSaveWatchSurvivesAnOnlineRouteSwitchAndReportsRealLossOnce() async throws {
        let polls = ControlledLinkPoll(), link = LinkObservation()
        let owner = link.watchID
        let watcher = Task { @MainActor in
            defer { polls.done = true }
            await SaveToPhone.watchLink(waitForPoll: polls.wait, ownsWatch: { link.isCurrent(owner) },
                                        isOnline: link.isOnline, onLost: link.stop)
        }
        defer { watcher.cancel(); polls.release(.failure(CancellationError())) }
        try await polls.waitUntilArmed()
        link.currentRoute = "Iroh"
        polls.release(.success(()))
        try await polls.waitUntilArmed()
        XCTAssertEqual(link.observedRoutes, ["Iroh"])
        XCTAssertTrue(link.stopped.isEmpty)
        link.online = false
        polls.release(.success(()))
        try await polls.waitUntilDone()
        await watcher.value
        XCTAssertEqual(link.statusReads, 2)
        XCTAssertEqual(link.stopped, ["first save"])
    }

    func testStockSaveLinksWatcherLifetimeToCancellationBeforeItCanStopTheCopy() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: companion.appendingPathComponent("iOS/MoongateCompanion/Views/SaveToPhoneSheet.swift"), encoding: .utf8)
        let cancel = try XCTUnwrap(source.range(of: "private func cancelWork()"))
        let following = try XCTUnwrap(source[cancel.upperBound...].range(of: "private func stop("))
        XCTAssertTrue(source[cancel.upperBound..<following.lowerBound].contains("stopWatchingLink()"))
        let finish = try XCTUnwrap(source.range(of: "private func finish(_ state: State)"))
        XCTAssertTrue(source[finish.upperBound..<cancel.lowerBound].contains("stopWatchingLink()"))
        let retire = try XCTUnwrap(source.range(of: "private func stopWatchingLink()"))
        let invalidate = try XCTUnwrap(source[retire.upperBound...].range(of: "linkWatchID = nil"))
        let abort = try XCTUnwrap(source[invalidate.upperBound...].range(of: "linkWatch?.cancel()"))
        XCTAssertLessThan(invalidate.lowerBound, abort.lowerBound)
        let watch = try XCTUnwrap(source.range(of: "private func watchLink(_ model: AppModel)"))
        let next = try XCTUnwrap(source[watch.upperBound...].range(of: "private func holdScreenAwake"))
        let route = source[watch.upperBound..<next.lowerBound]
        XCTAssertTrue(route.contains("await SaveToPhone.watchLink("))
        XCTAssertTrue(route.contains("ownsWatch: { self?.linkWatchID == owner }"))
        XCTAssertTrue(route.contains("isOnline: { model?.isOnline }"))
        XCTAssertTrue(route.contains("onLost: { self?.stop(Words.lost) }"))
        XCTAssertFalse(route.contains("try? await Task.sleep"))
    }

    @MainActor
    private final class LinkObservation {
        var watchID = UUID()
        var currentSave = "first save"
        var currentRoute = "LAN"
        var online = true
        private(set) var ownerReads = 0
        private(set) var observedRoutes: [String] = []
        private(set) var stopped: [String] = []
        var statusReads: Int { observedRoutes.count }

        func isCurrent(_ owner: UUID) -> Bool {
            ownerReads += 1
            return owner == watchID
        }

        func isOnline() -> Bool? {
            observedRoutes.append(currentRoute)
            return online
        }

        func stop() { stopped.append(currentSave) }
    }

    @MainActor
    private final class ControlledLinkPoll {
        private var pending: CheckedContinuation<Void, Error>?
        var done = false

        func wait() async throws {
            // Unlike Task.sleep this synthetic transport can still finish
            // normally after the caller cancels. No clock or network needed.
            try await withCheckedThrowingContinuation { pending = $0 }
        }

        func waitUntilArmed() async throws { try await waitUntil { pending != nil } }
        func waitUntilDone() async throws { try await waitUntil { done } }

        private func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !condition() {
                guard ContinuousClock.now < deadline else { throw LinkFixtureFailure.timedOut }
                try await Task.sleep(for: .milliseconds(1))
            }
        }

        private enum LinkFixtureFailure: Error { case timedOut }

        func release(_ result: Result<Void, Error>) {
            let continuation = pending
            pending = nil
            continuation?.resume(with: result)
        }
    }

    func testCompletedCopyCannotReplaceKeptBytesAfterPairingRetirement() throws {
        let started = SaveToPhone.PairingGeneration(UUID())
        let rePairedSameMac = SaveToPhone.PairingGeneration(UUID())
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let kept = scratch.appendingPathComponent("kept.bin")
        let pending = scratch.appendingPathComponent("pending.bin")
        let previous = Data([1, 2, 3]), complete = Data([9, 8, 7])
        try previous.write(to: kept)
        try complete.write(to: pending)
        var commits = 0
        func keep() throws {
            try Data(contentsOf: pending).write(to: kept, options: .atomic)
            commits += 1
        }

        for retired in [nil, rePairedSameMac] as [SaveToPhone.PairingGeneration?] {
            XCTAssertThrowsError(try started.commit(ifCurrent: retired, keep)) {
                XCTAssertEqual($0 as? SaveToPhone.Problem, .pairingChanged)
            }
            XCTAssertEqual(try Data(contentsOf: kept), previous)
            XCTAssertEqual(try Data(contentsOf: pending), complete)
            XCTAssertEqual(commits, 0)
        }

        // Transport and a local display name are not part of the guard.
        try started.commit(ifCurrent: started, keep)
        XCTAssertEqual(try Data(contentsOf: kept), complete)
        XCTAssertEqual(commits, 1)
    }

    func testStockSaveRechecksThePairingAfterSubtitlesBeforeItKeepsTheFile() throws {
        let companion = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func ios(_ path: String) throws -> String {
            try String(contentsOf: companion.appendingPathComponent("iOS/MoongateCompanion").appendingPathComponent(path),
                       encoding: .utf8)
        }
        let saver = try ios("Views/SaveToPhoneSheet.swift")
        let start = try XCTUnwrap(saver.range(of: "func start(_ item: RemoteItem, model: AppModel)"))
        let run = try XCTUnwrap(saver.range(of: "private func run(item: RemoteItem,"))
        XCTAssertTrue(saver[start.upperBound..<run.lowerBound].contains("model.savePairingGeneration(for: client.hostID)"))
        let completed = try XCTUnwrap(saver[run.upperBound...].range(of: "let subtitles = await subtitles.value"))
        let publish = try XCTUnwrap(saver[completed.upperBound...].range(of: "try generation.commit(ifCurrent: currentGeneration()) {"))
        let keep = try XCTUnwrap(saver[publish.upperBound...].range(of: "try store.keep("))
        XCTAssertFalse(saver[completed.upperBound..<keep.lowerBound].contains("await "))
        XCTAssertTrue(saver[completed.upperBound..<publish.lowerBound].contains("try Task.checkCancellation()"))
        let catchCleanup = try XCTUnwrap(saver[keep.upperBound...].range(of: "} catch {"))
        let removePartial = try XCTUnwrap(saver[catchCleanup.upperBound...].range(of: "removeCopy()"))
        XCTAssertFalse(saver[catchCleanup.upperBound..<removePartial.lowerBound].contains("store."))

        let model = try ios("Model/AppModel.swift")
        let adopt = try XCTUnwrap(model.range(of: "private func adopt(_ client: RemoteClient,"))
        let next = try XCTUnwrap(model[adopt.upperBound...].range(of: "private func joinLan("))
        let takeover = model[adopt.upperBound..<next.lowerBound]
        XCTAssertTrue(takeover.contains("self.client = client"))
        XCTAssertTrue(takeover.contains("pairing = p"))
        XCTAssertFalse(takeover.contains("savePairingEpoch"))

        XCTAssertTrue(model.contains("private var savePairingEpoch = UUID()"))
        let launch = try XCTUnwrap(model.range(of: "let stored = StoredPairing.load()"))
        let restored = try XCTUnwrap(model[launch.upperBound...].range(of: "pairing = stored"))
        XCTAssertFalse(model[launch.upperBound..<restored.lowerBound].contains("savePairingEpoch"))
        XCTAssertEqual(model.components(separatedBy: "\n").map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { $0.hasPrefix("pairing = ") }, ["pairing = stored", "pairing = p", "pairing = stored", "pairing = nil"])
        let freshPair = try XCTUnwrap(model.range(of: "let stored = StoredPairing(hostID: client.hostID,"))
        let assignPair = try XCTUnwrap(model[freshPair.upperBound...].range(of: "pairing = stored"))
        XCTAssertTrue(model[freshPair.upperBound..<assignPair.lowerBound].contains("savePairingEpoch = UUID()"))
        let forget = try XCTUnwrap(model.range(of: "private func forgetLocally(becauseMacForgot: Bool)"))
        let dropPair = try XCTUnwrap(model[forget.upperBound...].range(of: "pairing = nil"))
        XCTAssertTrue(model[forget.upperBound..<dropPair.lowerBound].contains("savePairingEpoch = UUID()"))
        let token = try XCTUnwrap(model.range(of: "func savePairingGeneration(for hostID: String)"))
        let gate = try XCTUnwrap(model[token.upperBound...].range(of: "return .init(savePairingEpoch)"))
        let admission = model[token.upperBound..<gate.lowerBound]
        XCTAssertTrue(admission.contains("guard !isForgetting, pairing?.hostID == hostID"))
        XCTAssertFalse(admission.contains("isOnline"))
        XCTAssertFalse(admission.contains("client"))
        XCTAssertFalse(admission.contains("pairedAt"))
    }

    private func file(_ id: String, _ role: RemoteFile.Role, container: String = "mp4", codec: VideoCodec? = .h264) -> RemoteFile {
        RemoteFile(id: id, name: "\(id).\(container)", role: role, size: 10, container: container,
                   video: codec.map { VideoTrackInfo(codec: $0, width: 1920, height: 1080) })
    }

    /// The one the player picks, so the kept video plays as it does from
    /// the Mac, its subtitles drawn by the app.
    func testTheCleanVersionComesFirstAsThePlayerPicksIt() {
        let files = [file("b", .burned), file("p", .playbackCopy), file("o", .original)]
        XCTAssertEqual(SaveToPhone.file(in: files, decoders: [.h264])?.id, "o")
        XCTAssertEqual(SaveToPhone.file(in: [file("b", .burned), file("p", .playbackCopy)], decoders: [.h264])?.id, "p")
        XCTAssertEqual(SaveToPhone.file(in: [file("b", .burned)], decoders: [.h264])?.id, "b", "Only a burned copy: that one")
        guard case let .play(chosen, _) = PlaybackChoice.choose(files: files, decoders: [.h264]) else { return XCTFail() }
        XCTAssertEqual(SaveToPhone.file(in: files, decoders: [.h264])?.id, chosen.id)
        XCTAssertNil(SaveToPhone.file(in: [], decoders: [.h264]))
    }

    func testOneThePhonePlaysWinsOverOneItCannot() {
        let files = [file("b", .burned, container: "mkv"), file("o", .original, codec: .av1), file("p", .playbackCopy)]
        XCTAssertEqual(SaveToPhone.file(in: files, decoders: [.h264])?.id, "p")
        // Nothing plays here: still the clean one, for Files.
        XCTAssertEqual(SaveToPhone.file(in: files, decoders: [])?.id, "o")
    }

    func testSavedDialogueCanRecoverWithoutPictureLabels() {
        let item = RemoteItem(id: "movie", title: "Film", addedAt: .now, updatedAt: .now,
                              subtitleTracks: [.init(originalLanguage: "en", targetLanguage: "zh")])
        let loaded = RemoteSubtitles(originalLanguage: "en", targetLanguage: "zh", cues: [
            .init(start: 1, end: 2, original: "Hi", translation: "你好")
        ])
        let empty = RemoteSubtitles(originalLanguage: nil, targetLanguage: nil, cues: [])
        XCTAssertTrue(SaveToPhone.needsSubtitles(for: item, cached: nil))
        XCTAssertTrue(SaveToPhone.needsSubtitles(for: item, cached: empty))
        let recovered = SaveToPhone.merging(loaded, into: nil, localTranscript: false)
        XCTAssertEqual(recovered, loaded)
        XCTAssertFalse(SaveToPhone.needsSubtitles(for: item, cached: recovered))
        XCTAssertEqual(SaveToPhone.merging(empty, into: recovered, localTranscript: false), loaded)
    }

    func testPartialRefreshKeepsDialogueAndScreenTextIndependently() {
        let label = RemoteScreenLabel(start: 0, end: 1, x: 0, y: 0, width: 0.5, height: 0.5, text: "路口")
        let local = RemoteSubtitles(originalLanguage: "en", targetLanguage: nil,
                                    cues: [.init(start: 1, end: 2, original: "Local")])
        let picture = RemoteSubtitles(originalLanguage: nil, targetLanguage: "zh", cues: [], screenLabels: [label])
        let combined = SaveToPhone.merging(picture, into: local, localTranscript: true)
        XCTAssertEqual(combined.cues, local.cues)
        XCTAssertEqual(combined.originalLanguage, "en")
        XCTAssertEqual(combined.screenLabels, [label])
        let remote = RemoteSubtitles(originalLanguage: "en", targetLanguage: "zh",
                                     cues: [.init(start: 1, end: 2, original: "Remote")], screenLabels: [])
        XCTAssertEqual(SaveToPhone.merging(remote, into: combined, localTranscript: true), combined)
        let refreshed = SaveToPhone.merging(remote, into: picture, localTranscript: false)
        XCTAssertEqual(refreshed.cues, remote.cues)
        XCTAssertEqual(refreshed.screenLabels, [label])
        let item = RemoteItem(id: "movie", title: "Film", addedAt: .now, updatedAt: .now, hasScreenText: true)
        XCTAssertTrue(SaveToPhone.needsSubtitles(for: item, cached: local))
        XCTAssertFalse(SaveToPhone.needsSubtitles(for: item, cached: remote), "No displayable labels is a valid reply")
    }

    func testRefreshRequiresTheSameMacAndSavedFile() {
        let saved = file("f", .original)
        let item = RemoteItem(id: "movie", title: "Film", addedAt: .now, updatedAt: .now, files: [saved])
        XCTAssertTrue(SaveToPhone.matches(saved, sourceHost: "A", host: "A", listing: item))
        XCTAssertTrue(SaveToPhone.matches(saved, sourceHost: nil, host: "A", listing: item))
        XCTAssertFalse(SaveToPhone.matches(saved, sourceHost: "A", host: "B", listing: item))
        let replaced = file("new", .original)
        XCTAssertFalse(SaveToPhone.matches(replaced, sourceHost: nil, host: "A", listing: item))
        XCTAssertFalse(SaveToPhone.matches(replaced, sourceHost: "A", host: "A", listing: item))
    }

    func testCaptionedExportRequiresEveryAdvertisedComponent() {
        let item = RemoteItem(id: "clip", title: "Clip", addedAt: .now, updatedAt: .now,
                              subtitleTracks: [.init(originalLanguage: "en", targetLanguage: "zh")], hasScreenText: true)
        let label = RemoteScreenLabel(start: 0, end: 1, x: 0, y: 0, width: 0.5, height: 0.5, text: "A")
        var tracks = RemoteSubtitles(originalLanguage: "en", targetLanguage: "zh", cues: [], screenLabels: [label])
        XCTAssertTrue(SaveToPhone.needsSubtitles(for: item, cached: tracks))
        tracks.cues = [.init(start: 0, end: 1, original: "Hello")]
        tracks.screenLabels = nil
        XCTAssertTrue(SaveToPhone.needsSubtitles(for: item, cached: tracks))
        tracks.screenLabels = []
        XCTAssertFalse(SaveToPhone.needsSubtitles(for: item, cached: tracks))
    }

    func testInterruptedReadContinuesOnlyUndeliveredBytes() throws {
        let first = ReplyHeader(ok: true, byteCount: 6, totalSize: 10, fileRange: .init(fileID: "file", offset: 4))
        var lan = try RemoteReadProgress(fileID: "file", offset: 4, length: 100, header: first)
        try lan.accept(2)
        let suffix = try XCTUnwrap(lan.suffix)
        XCTAssertEqual(suffix.offset, 6)
        XCTAssertEqual(suffix.length, 4)
        XCTAssertEqual(suffix.totalSize, 10)

        let second = ReplyHeader(ok: true, byteCount: 4, totalSize: 10, fileRange: .init(fileID: "file", offset: 6))
        var iroh = try RemoteReadProgress(fileID: "file", offset: suffix.offset, length: suffix.length, header: second, continuingTotal: suffix.totalSize)
        try iroh.accept(1)
        try iroh.accept(3)
        XCTAssertEqual(lan.delivered + iroh.delivered, 6)
        XCTAssertEqual(iroh.remaining, 0)
        XCTAssertNil(iroh.suffix)
    }

    func testReadRejectsAnUnverifiedOrChangedContinuationBeforeBytes() throws {
        let expectedRange = ReplyHeader.FileRange(fileID: "file", offset: 6)
        for header in [
            ReplyHeader(ok: true, byteCount: 4, totalSize: 10),
            ReplyHeader(ok: true, byteCount: 4, totalSize: 11, fileRange: expectedRange),
            ReplyHeader(ok: true, byteCount: 4, totalSize: 10, fileRange: .init(fileID: "other", offset: 6)),
            ReplyHeader(ok: true, byteCount: 4, totalSize: 10, fileRange: .init(fileID: "file", offset: 5)),
            ReplyHeader(ok: true, byteCount: 5, totalSize: 10, fileRange: expectedRange),
            ReplyHeader(ok: true, byteCount: 3, totalSize: 10, fileRange: expectedRange),
            ReplyHeader(ok: true, byteCount: 4, fileRange: expectedRange),
            ReplyHeader(ok: true, totalSize: 10, fileRange: expectedRange),
            ReplyHeader(ok: true, byteCount: 4, totalSize: 5, fileRange: expectedRange)
        ] {
            XCTAssertThrowsError(try RemoteReadProgress(fileID: "file", offset: 6, length: 4, header: header, continuingTotal: 10)) {
                XCTAssertEqual($0 as? RemoteReadProgress.Problem, .invalidHeader)
            }
        }
    }

    func testLegacyReadRemainsUsableButCannotResumeAfterDelivery() throws {
        let legacy = ReplyHeader(ok: true, byteCount: 4, totalSize: 10)
        let header = try RemoteJSON.decoder.decode(ReplyHeader.self, from: RemoteJSON.encoder.encode(legacy))
        XCTAssertNil(header.fileRange)
        var read = try RemoteReadProgress(fileID: "file", offset: 6, length: 4, header: header)
        try read.accept(2)
        XCTAssertNil(read.suffix)
        try read.accept(2)
        XCTAssertEqual(read.remaining, 0)
    }

    func testZeroByteReadAndClippedReadAtEndRemainValid() throws {
        let empty = ReplyHeader(ok: true, byteCount: 0, totalSize: 10, fileRange: .init(fileID: "file", offset: 10))
        let end = try RemoteReadProgress(fileID: "file", offset: 10, length: Int64.max, header: empty)
        XCTAssertEqual(end.remaining, 0)
        XCTAssertNil(end.suffix)
        let sizeOnly = try RemoteReadProgress(fileID: "file", offset: 0, length: 0, header: ReplyHeader(ok: true, byteCount: 0, totalSize: 10))
        XCTAssertEqual(sizeOnly.totalSize, 10)
        XCTAssertEqual(sizeOnly.remaining, 0)
    }

    func testReadRejectsAnOversizedOrEmptyChunkWithoutAdvancing() throws {
        let header = ReplyHeader(ok: true, byteCount: 5, totalSize: Int64.max, fileRange: .init(fileID: "file", offset: Int64.max - 5))
        var read = try RemoteReadProgress(fileID: "file", offset: Int64.max - 5, length: Int64.max, header: header)
        XCTAssertNil(read.suffix)
        try read.accept(4)
        XCTAssertEqual(read.suffix?.offset, Int64.max - 1)
        for invalidCount in [0, 2] {
            XCTAssertThrowsError(try read.accept(invalidCount)) {
                XCTAssertEqual($0 as? RemoteReadProgress.Problem, .invalidChunk)
            }
            XCTAssertEqual(read.delivered, 4)
        }
        try read.accept(1)
        XCTAssertNil(read.suffix)
    }

    func testPiecesCoverTheFileOnce() {
        XCTAssertEqual(SaveToPhone.pieces(size: 0), [])
        XCTAssertEqual(SaveToPhone.pieces(size: 10, length: 4).map(\.offset), [0, 4, 8])
        XCTAssertEqual(SaveToPhone.pieces(size: 10, length: 4).map(\.length), [4, 4, 2])
        XCTAssertEqual(SaveToPhone.pieces(size: 8, length: 4).map(\.length), [4, 4])
        let big = SaveToPhone.pieces(size: 3_000_000_123)
        XCTAssertEqual(big.reduce(0) { $0 + $1.length }, 3_000_000_123)
        XCTAssertEqual(big.last.map { $0.offset + $0.length }, 3_000_000_123)
    }

    func testThePhoneKeepsSomeRoom() {
        XCTAssertTrue(SaveToPhone.fits(size: 100, available: 100 + SaveToPhone.spareBytes))
        XCTAssertFalse(SaveToPhone.fits(size: 100, available: 99 + SaveToPhone.spareBytes))
    }

    func testTheFileIsNamedAfterTheVideo() {
        let f = file("abc", .burned)
        XCTAssertEqual(SaveToPhone.fileName(title: "群青 / YOASOBI: Live", file: f), "群青 YOASOBI Live.mp4")
        XCTAssertEqual(SaveToPhone.fileName(title: "  ", file: f), "abc.mp4")
        XCTAssertEqual(SaveToPhone.fileName(title: "..hidden", file: f), "hidden.mp4")
        XCTAssertEqual(SaveToPhone.fileName(title: String(repeating: "长", count: 200), file: f).count, 84)
        let noExtension = RemoteFile(id: "x", name: "x", role: .original, size: 1, container: "mov")
        XCTAssertEqual(SaveToPhone.fileName(title: "t", file: noExtension), "t.mov")
    }

    func testPiecesAddUpOnlyWhenWhole() throws {
        var progress = SaveToPhone.Progress(size: 10)
        let pieces = SaveToPhone.pieces(size: 10, length: 6)
        XCTAssertEqual(try progress.accept(6, in: pieces[0]), 0)
        try progress.finish(pieces[0], totalSize: 10)
        XCTAssertEqual(progress.fraction, 0.6, accuracy: 0.001)
        // A short second piece: the connection ended.
        XCTAssertEqual(try progress.accept(3, in: pieces[1]), 6)
        XCTAssertThrowsError(try progress.finish(pieces[1], totalSize: 10)) { XCTAssertEqual($0 as? SaveToPhone.Problem, .incomplete) }
        XCTAssertFalse(progress.isComplete)
    }

    func testPiecesSideBySideEachGoWhereTheyBelong() throws {
        var progress = SaveToPhone.Progress(size: 12)
        let pieces = SaveToPhone.pieces(size: 12, length: 4)
        XCTAssertEqual(try progress.accept(2, in: pieces[1]), 4)
        XCTAssertEqual(try progress.accept(3, in: pieces[2]), 8)
        XCTAssertEqual(try progress.accept(2, in: pieces[1]), 6)
        XCTAssertEqual(try progress.accept(4, in: pieces[0]), 0)
        XCTAssertEqual(try progress.accept(1, in: pieces[2]), 11)
        for piece in pieces { try progress.finish(piece, totalSize: 12) }
        XCTAssertTrue(progress.isComplete)
    }

    func testAFileThatChangedSizeStops() throws {
        var progress = SaveToPhone.Progress(size: 10)
        XCTAssertThrowsError(try progress.finish(SaveToPhone.Piece(offset: 0, length: 0), totalSize: 12)) {
            XCTAssertEqual($0 as? SaveToPhone.Problem, .fileChanged)
        }
        // More than the piece asked for, or a piece past the file's end.
        let first = SaveToPhone.Piece(offset: 0, length: 6)
        XCTAssertThrowsError(try progress.accept(7, in: first)) { XCTAssertEqual($0 as? SaveToPhone.Problem, .fileChanged) }
        XCTAssertThrowsError(try progress.accept(1, in: SaveToPhone.Piece(offset: 8, length: 6))) {
            XCTAssertEqual($0 as? SaveToPhone.Problem, .fileChanged)
        }
        XCTAssertEqual(progress.received, 0)
    }
}
