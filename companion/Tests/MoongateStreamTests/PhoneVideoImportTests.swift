import MoongateRemoteCore
import XCTest
@testable import MoongateStream

@MainActor private final class ImportHost: PhoneImportHost {
    let url: URL
    var uploadPairing: SaveToPhone.PairingGeneration? = .init(UUID())
    var online = true, supportsUpload = true
    var uploadTarget: PhoneUploadTarget {
        guard let uploadPairing, online else { return .offline }
        return supportsUpload ? .ready(uploadPairing) : .unsupported
    }
    var copies = 0, localCalls = 0
    var uploads = [(UUID, PhoneVideoImport.MacApproval?)]()
    var uploadError: Error?
    var sendsWholeFile = true
    var localError: Error?
    var onCopy: (() -> Void)?
    var onProcessing: (() -> Void)?
    var cloudSpeech: PhoneCloudSpeech?
    var api: PhoneImportTranslation?
    var saved: RemoteSubtitles?
    let sample = RemoteSubtitles(originalLanguage: "en", targetLanguage: nil,
                                 cues: [.init(start: 1.25, end: 2.75, original: "synthetic")])
    let defaults: UserDefaults
    let domain = "test.import." + UUID().uuidString

    init() throws {
        url = try phoneAudio()
        defaults = UserDefaults(suiteName: domain)!
    }

    func clean() {
        try? FileManager.default.removeItem(at: url)
        defaults.removePersistentDomain(forName: domain)
    }

    func copyVideo(_ source: URL, progress: @MainActor @Sendable (PhoneVideoCopy.Progress) -> Void) async throws -> ImportedVideo {
        copies += 1
        progress(.copying(1))
        progress(.validating)
        onCopy?()
        return ImportedVideo(id: "clip", url: url, duration: 0.25, size: Int64(try Data(contentsOf: url).count))
    }

    func upload(_ video: ImportedVideo, requestID: UUID, approval: PhoneVideoImport.MacApproval?,
                progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> UploadReply {
        uploads.append((requestID, approval))
        progress(1, 2)
        if sendsWholeFile { progress(2, 2) }
        await Task.yield()
        onProcessing?()
        try Task.checkCancellation()
        if let uploadError { throw uploadError }
        return .init(itemID: "mac-clip", taskID: "queued")
    }

    func transcribeLocally(_ id: String, progress: @escaping @MainActor (Double) -> Void) async throws {
        localCalls += 1
        progress(0.5)
        onProcessing?()
        try Task.checkCancellation()
        if let localError { throw localError }
        saved = sample
    }

    func transcript(_ video: ImportedVideo) -> RemoteSubtitles? { saved }

    func save(_ transcript: RemoteSubtitles, for video: ImportedVideo, replacing: RemoteSubtitles?) throws {
        guard replacing == saved else { throw PhoneImportError.changed }
        saved = transcript
    }

    func translationService(_ service: StreamTranslation) -> PhoneImportTranslation? { api }
}

@MainActor final class PhoneVideoImportTests: XCTestCase {
    private func offer(_ job: PhoneVideoImport) throws -> PhoneVideoImport.Offer {
        guard case .needsConfirmation(let value) = job.state else { throw PhoneImportError.serviceChanged }
        return value
    }

    func testClearingLeavesWorkAndQuestionsAloneAndNamesEachRun() async throws {
        let stub = SpeechStub()
        let host = try ImportHost()
        defer { host.clean() }
        host.cloudSpeech = try stub.service()
        let job = PhoneVideoImport(host: host, defaults: host.defaults)
        job.location = .cloud
        let before = job.run
        job.start(host.url, translation: .original)
        XCTAssertEqual(job.title, host.url.deletingPathExtension().lastPathComponent)
        XCTAssertNotEqual(job.run, before)
        job.clear()
        XCTAssertNotEqual(job.state, .idle)
        await job.worker?.value
        let question = try offer(job)
        job.clear()
        XCTAssertEqual(job.state, .needsConfirmation(question))
        job.cancel()
        XCTAssertTrue(job.canRelocate)
        job.clear()
        XCTAssertEqual(job.state, .idle)
        XCTAssertFalse(job.canRetry)
        XCTAssertFalse(job.canRelocate)
        XCTAssertNotNil(job.video)
    }

    func testAllLocationsOnlineOfflineAndRememberedWithNoImplicitUpload() async throws {
        let stub = SpeechStub()
        for route in PhoneImportLocation.allCases {
            for online in [true, false] {
                let host = try ImportHost()
                defer { host.clean() }
                host.online = online
                host.cloudSpeech = try stub.service()
                let job = PhoneVideoImport(host: host, defaults: host.defaults)
                job.location = route
                XCTAssertEqual(PhoneVideoImport(host: host, defaults: host.defaults).location, route)
                job.start(host.url, translation: .original)
                await job.worker?.value
                if route == .cloud {
                    let challenge = try offer(job)
                    guard case .speech = challenge.kind else { return XCTFail() }
                    XCTAssertTrue(challenge.message.contains("speech.invalid"))
                    XCTAssertTrue(challenge.message.contains("音频"))
                    XCTAssertFalse(challenge.message.contains(host.url.lastPathComponent))
                } else if route == .phone || (route == .automatic && !online) {
                    XCTAssertEqual(job.state, .completed)
                    XCTAssertEqual(host.localCalls, 1)
                } else if online {
                    XCTAssertEqual(job.state, .sentToMac(.init(itemID: "mac-clip", taskID: "queued")))
                    XCTAssertEqual(host.uploads.count, 1)
                } else {
                    XCTAssertEqual(job.state, .failed(.offline))
                    XCTAssertEqual(host.localCalls, 0)
                    host.online = true
                    job.retry()
                    await job.worker?.value
                    XCTAssertEqual(host.uploads.count, 1)
                }
                XCTAssertEqual(host.copies, 1)
                XCTAssertNotNil(job.video)
            }
        }
        let calls = await stub.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testAutomaticFallbackOnUnsupportedOrDisconnectedUploadButNeverOnRefusalOrExplicitMac() async throws {
        for route in [PhoneImportLocation.automatic, .mac] {
            for scenario in 0...3 {
                let host = try ImportHost()
                defer { host.clean() }
                switch scenario {
                case 0: host.supportsUpload = false
                case 1: host.uploadError = PhoneImportError.offline
                case 2: host.uploadError = RemoteFailure(.unsupported, "update")
                default: host.uploadError = RemoteFailure(.refused, "busy")
                }
                let job = PhoneVideoImport(host: host, defaults: host.defaults)
                job.location = route
                job.start(host.url, translation: .original)
                await job.worker?.value
                let fallback = route == .automatic && scenario < 3
                XCTAssertEqual(host.localCalls, fallback ? 1 : 0)
                XCTAssertEqual(job.canRetry, !fallback)
                if !fallback {
                    let id = host.uploads.first?.0
                    host.uploadError = nil
                    host.supportsUpload = true
                    job.retry()
                    await job.worker?.value
                    XCTAssertEqual(host.copies, 1)
                    XCTAssertEqual(job.state, .sentToMac(.init(itemID: "mac-clip", taskID: "queued")))
                    if let id { XCTAssertEqual(host.uploads.last?.0, id) }
                }
            }
        }
    }

    func testAnUncertainEndAfterTheWholeFileWasSentNeverAllowsASecondRun() async throws {
        let ends: [(error: Error, shown: PhoneImportError?)] = [
            (RemoteFailure(.notPaired, "removed"), .receiptLost),
            (PhoneImportError.pairingChanged, .receiptLost),
            (RemoteFailure(.hostError, "library"), nil),
        ]
        for end in ends {
            let host = try ImportHost()
            defer { host.clean() }
            host.uploadError = end.error
            let job = PhoneVideoImport(host: host, defaults: host.defaults)
            job.location = .automatic
            job.start(host.url, translation: .original)
            await job.worker?.value
            if let shown = end.shown { XCTAssertEqual(job.state, .failed(shown)) }
            XCTAssertTrue(job.canRetry)
            XCTAssertFalse(job.canRelocate)

            // Away from the Mac, a retry still does not move to the phone.
            host.online = false
            job.retry()
            await job.worker?.value
            XCTAssertEqual(job.state, .failed(.receipt))
            XCTAssertEqual(host.localCalls, 0)

            // Back with it, the same request, so the Mac can recognise it.
            host.online = true
            host.uploadError = nil
            job.retry()
            await job.worker?.value
            XCTAssertEqual(host.uploads.count, 2)
            XCTAssertEqual(host.uploads.first?.0, host.uploads.last?.0)
            XCTAssertEqual(job.state, .sentToMac(.init(itemID: "mac-clip", taskID: "queued")))
        }
    }

    func testAnotherPairingAfterAnUncertainEndGetsNoSecondUpload() async throws {
        let host = try ImportHost()
        defer { host.clean() }
        host.uploadError = RemoteFailure(.notPaired, "removed")
        let job = PhoneVideoImport(host: host, defaults: host.defaults)
        job.location = .automatic
        job.start(host.url, translation: .original)
        await job.worker?.value
        host.uploadPairing = .init(UUID())
        host.uploadError = nil
        job.retry()
        await job.worker?.value
        XCTAssertEqual(job.state, .failed(.receiptLost))
        XCTAssertEqual(host.uploads.count, 1)
        XCTAssertEqual(host.localCalls, 0)
    }

    func testAnEndBeforeTheWholeFileWasSentStillLeavesTheChoice() async throws {
        for (error, local) in [(RemoteFailure(.notPaired, "removed") as Error, 1), (RemoteFailure(.hostError, "disk"), 0)] {
            let host = try ImportHost()
            defer { host.clean() }
            host.sendsWholeFile = false
            host.uploadError = error
            let job = PhoneVideoImport(host: host, defaults: host.defaults)
            job.location = .automatic
            job.start(host.url, translation: .original)
            await job.worker?.value
            XCTAssertEqual(host.localCalls, local)
            if local == 0 { XCTAssertTrue(job.canRelocate) }
        }
    }

    func testCopyMustNotSilentlyRetargetAnotherMacAndUnknownReceiptStaysOnMac() async throws {
        let host = try ImportHost()
        defer { host.clean() }
        let job = PhoneVideoImport(host: host, defaults: host.defaults)
        host.online = false
        host.onCopy = { [weak host] in host?.online = true; host?.uploadPairing = .init(UUID()) }
        job.location = .mac
        job.start(host.url, translation: .original)
        await job.worker?.value
        XCTAssertTrue(host.uploads.isEmpty)
        XCTAssertEqual(job.state, .failed(.pairingChanged))
        host.onCopy = nil
        job.location = .cloud
        job.retry(at: .mac)
        XCTAssertEqual(job.location, .cloud)
        await job.worker?.value
        XCTAssertEqual(host.uploads.count, 1)
        XCTAssertEqual(host.copies, 1)
        host.uploadError = PhoneImportError.receipt
        job.location = .automatic
        job.start(host.url, translation: .original)
        await job.worker?.value
        XCTAssertEqual(job.state, .failed(.receipt))
        host.online = false
        job.retry()
        await job.worker?.value
        XCTAssertEqual(host.localCalls, 0)
        XCTAssertTrue(job.canRetry)
    }

    func testReplacingTheVideoBetweenDisclosureAndConsentPreventsAnyRequest() async throws {
        let host = try ImportHost()
        defer { host.clean() }
        let stub = SpeechStub()
        host.cloudSpeech = try stub.service()
        let job = PhoneVideoImport(host: host, defaults: host.defaults)
        job.location = .cloud
        job.start(host.url)
        await job.worker?.value
        let first = try offer(job)
        try Data(contentsOf: host.url).write(to: host.url, options: .atomic)
        job.confirm(first)
        await job.worker?.value
        let calls = await stub.calls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(job.state, .failed(.changed))
    }

    func testAutomaticTranslationUsesF3LocalRoutesEvenWhenAnAPIIsConfigured() async throws {
        let host = try ImportHost()
        defer { host.clean() }
        host.uploadPairing = nil
        host.api = .init(endpoint: try XCTUnwrap(StreamTranslation.openAI.preset), revision: UUID()) { _ in
            XCTFail("No API consent")
            throw SubtitleEndpoint.Problem.changed
        }
        let runtime = SubtitleTranslationRuntime(readiness: { pair in
            .init(for: pair, system: .languagePackOnly, appleIntelligence: .ready)
        }, engines: .init(system: { _, _ in XCTFail("Unverified system engine"); return [] },
                          appleIntelligence: { cues, _ in cues.map { .init(id: $0.id, text: "本机译文") } }))
        let job = PhoneVideoImport(host: host, defaults: host.defaults, runtime: runtime)
        job.start(host.url)
        await job.worker?.value
        XCTAssertEqual(job.state, .completed)
        XCTAssertEqual(job.route, .phone)
        XCTAssertEqual(host.saved?.cues.first?.translation, "本机译文")
        XCTAssertEqual(host.saved?.cues.first?.original, "synthetic")
        XCTAssertTrue(host.uploads.isEmpty)
    }

    func testCloudSpeechApprovalDoesNotApproveCloudTranslation() async throws {
        let host = try ImportHost()
        defer { host.clean() }
        let stub = SpeechStub()
        host.cloudSpeech = try stub.service()
        host.api = .init(endpoint: try XCTUnwrap(StreamTranslation.openAI.preset), revision: UUID()) { _ in
            XCTFail("Speech consent must not authorize translation")
            throw SubtitleEndpoint.Problem.changed
        }
        let job = PhoneVideoImport(host: host, defaults: host.defaults)
        job.location = .cloud
        job.start(host.url, translation: .openAI)
        await job.worker?.value
        let speech = try offer(job)
        job.confirm(speech)
        await job.worker?.value
        guard case .translation = try offer(job).kind else { return XCTFail() }
        job.confirm(speech)
        XCTAssertFalse(job.busy)
        job.cancel()
        XCTAssertEqual(host.saved?.cues.first?.original, "synthetic audio")
        XCTAssertNil(host.saved?.cues.first?.translation)
        let count = await stub.calls.count
        XCTAssertEqual(count, 1)
    }

    func testMacPaymentRequiresTheCurrentChallengePreservingTheRequest() async throws {
        let host = try ImportHost()
        defer { host.clean() }
        let job = PhoneVideoImport(host: host, defaults: host.defaults)
        host.uploadError = RemoteFailure(.needsPaidConfirmation, "offer", paidSteps: [.cloudRecognition], paidService: "first")
        job.start(host.url)
        await job.worker?.value
        let first = try offer(job)
        XCTAssertNil(host.uploads.first?.1)
        host.uploadError = RemoteFailure(.needsPaidConfirmation, "new", paidSteps: [.translation], paidService: "second")
        job.confirm(first)
        await job.worker?.value
        let second = try offer(job)
        XCTAssertEqual(host.uploads.last?.1?.steps, [.cloudRecognition])
        XCTAssertEqual(host.uploads.last?.1?.service, "first")
        job.confirm(first)
        XCTAssertFalse(job.busy)
        host.uploadError = nil
        job.confirm(second)
        await job.worker?.value
        XCTAssertEqual(host.uploads.last?.1?.service, "second")
        XCTAssertEqual(host.uploads.last?.1?.steps, [.translation])
        XCTAssertEqual(Set(host.uploads.map(\.0)).count, 1)
        XCTAssertEqual(host.localCalls, 0)
        XCTAssertEqual(host.copies, 1)
    }

    func testUnconfiguredOrChangedOrCancelledSpeechDoesNotRequestAndRetryRequiresFreshConsent() async throws {
        let host = try ImportHost()
        defer { host.clean() }
        let job = PhoneVideoImport(host: host, defaults: host.defaults)
        let stub = SpeechStub()
        job.location = .cloud
        job.start(host.url, translation: .original)
        await job.worker?.value
        XCTAssertEqual(job.state, .failed(.notConfigured))
        host.cloudSpeech = try stub.service()
        job.retry()
        await job.worker?.value
        let first = try offer(job)
        host.cloudSpeech = try stub.service()
        job.confirm(first)
        await job.worker?.value
        XCTAssertNotEqual(try offer(job), first)
        job.cancel()
        job.confirm(first)
        XCTAssertEqual(job.state, .cancelled)
        let before = await stub.calls
        XCTAssertTrue(before.isEmpty)
        job.retry()
        await job.worker?.value
        await stub.configure(status: 503)
        job.confirm(try offer(job))
        await job.worker?.value
        XCTAssertEqual(job.state, .failed(.network))
        XCTAssertNil(host.saved)
        await stub.configure(status: 200)
        job.retry()
        await job.worker?.value
        let afterFailure = await stub.calls
        XCTAssertEqual(afterFailure.count, 1)
        job.confirm(try offer(job))
        await job.worker?.value
        XCTAssertEqual(job.state, .completed)
        XCTAssertEqual(host.saved?.cues.count, 1)
        XCTAssertTrue(host.uploads.isEmpty)
        XCTAssertEqual(host.localCalls, 0)
        XCTAssertEqual(host.copies, 1)
    }

    func testCancellingActiveProcessingOnEachRouteRetainsExactlyOnePlayableCopy() async throws {
        for route in PhoneImportLocation.allCases {
            let host = try ImportHost()
            defer { host.clean() }
            let job = PhoneVideoImport(host: host, defaults: host.defaults)
            job.location = route
            host.onProcessing = { [weak job] in job?.cancel() }
            let stub = SpeechStub()
            host.cloudSpeech = try stub.service()
            job.start(host.url, translation: .original)
            await job.worker?.value
            if route == .cloud {
                await stub.configure(status: 200, pause: true)
                job.confirm(try offer(job))
                for _ in 0..<200 {
                    if await !stub.calls.isEmpty { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                let count = await stub.calls.count
                XCTAssertEqual(count, 1)
                job.cancel()
                await job.worker?.value
            }
            XCTAssertEqual(job.state, .cancelled)
            XCTAssertTrue(job.canRetry)
            XCTAssertNotNil(job.video)
            XCTAssertNil(host.saved)
            XCTAssertEqual(host.copies, 1)
        }
    }

    func testLocalReadinessFailureRetryThenSeparateAPIAuthorizationAndOriginalPreservation() async throws {
        let host = try ImportHost()
        defer { host.clean() }
        let job = PhoneVideoImport(host: host, defaults: host.defaults)
        job.location = .phone
        host.localError = PhoneImportError.message("not ready")
        job.start(host.url, translation: .openAI)
        await job.worker?.value
        XCTAssertEqual(job.state, .failed(.message("not ready")))
        XCTAssertTrue(host.uploads.isEmpty)
        host.localError = nil
        host.api = .init(endpoint: try XCTUnwrap(StreamTranslation.openAI.preset), revision: UUID()) { _ in
            XCTFail("No consent for old service")
            throw SubtitleEndpoint.Problem.changed
        }
        job.retry()
        await job.worker?.value
        let first = try offer(job)
        host.api = .init(endpoint: try XCTUnwrap(StreamTranslation.openAI.preset), revision: UUID()) { _ in
            throw SubtitleEndpoint.Problem.format
        }
        job.confirm(first)
        await job.worker?.value
        let second = try offer(job)
        job.confirm(second)
        await job.worker?.value
        XCTAssertTrue(job.canRetry)
        XCTAssertEqual(host.saved, host.sample)
        host.api = .init(endpoint: try XCTUnwrap(StreamTranslation.openAI.preset), revision: UUID()) { _ in
            #"[{"id":"0","text":"译文"}]"#
        }
        job.retry()
        await job.worker?.value
        job.confirm(try offer(job))
        await job.worker?.value
        XCTAssertEqual(job.state, .completed)
        XCTAssertEqual(host.localCalls, 2)
        XCTAssertEqual(host.copies, 1)
        XCTAssertEqual(host.saved?.cues.first?.translation, "译文")
        XCTAssertEqual(host.saved?.cues.first?.start, 1.25)
        XCTAssertEqual(host.saved?.cues.first?.end, 2.75)
    }
}
