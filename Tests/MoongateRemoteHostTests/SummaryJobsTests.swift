import Foundation
import MoongateCore
import MoongateRemoteCore
@testable import MoongateRemoteHost
import XCTest

@MainActor
final class SummaryJobsTests: XCTestCase {
    func testLocalAndRemoteCannotGenerateTogether() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertTrue(IllustratedSummary.claim(path))
        XCTAssertFalse(IllustratedSummary.claim(path))
        IllustratedSummary.release(path)
        XCTAssertTrue(IllustratedSummary.claim(path))
        IllustratedSummary.release(path)
    }

    private let device = Fixture.device
    private let track = SubtitleDocument(targetLanguage: "zh", style: .bilingual, cues: [
        .init(start: 0, end: 1, original: "A"), .init(start: 1, end: 2, original: "B")
    ])

    private func edition(second: Double = 1, frame: Double = 0.5, overview: String = "A and B") -> RemoteSummary {
        .init(cueCount: 2, overview: overview, relations: [], chapters: [
            .init(title: "A", lead: "First", seconds: 0, jpeg: Data(), frameSeconds: frame,
                  paragraphs: [.init(kind: "要点", text: "First", seconds: 0)], relations: []),
            .init(title: "B", lead: "Last", seconds: second, jpeg: Data(), frameSeconds: 1.5,
                  paragraphs: [.init(kind: "案例", text: "Last", seconds: 1)], relations: [])
        ])
    }

    func testImportValidatesSubtitleClockAndCitations() async throws {
        let imported = try AppLibrarySource.importText(edition(), document: track)
        XCTAssertEqual(imported.sections.map(\.first), [1,2])
        XCTAssertEqual(imported.sections.last?.chapter?.paragraphs.first?.kind, .example)
        XCTAssertThrowsError(try AppLibrarySource.importText(edition(second: 8), document: track))
        XCTAssertThrowsError(try AppLibrarySource.importText(edition(frame: 4), document: track))
    }

    func testAccountChangeDuringResolutionRequiresAnotherConfirmation() async throws {
        let jobs = SummaryJobs()
        let item = UUID()
        let result = await jobs.begin(item: item, consent: nil) { throw VideoSummary.Failure.confirmationRequired }
        guard case .working(let id) = result else { return XCTFail() }
        for _ in 0..<100 {
            let state = await jobs.status(item: item, job: id)
            if state != result {
                XCTAssertEqual(state, .failed(.changed))
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Summary job did not finish")
    }

    func testOfferIsBoundToDeviceAndModelAndConsumedOnlyOnce() async throws {
        let jobs = SummaryJobs()
        var settings = AppSettings(translationEngine: .openAICompatible, translationBaseURL: "https://example.org",
                                   translationModel: "Test", translationFollowsDefault: false)
        let input = SummaryJobs.Input(item: UUID(), version: UUID(), title: "Example", digest: "d",
                                      service: settings.videoSummaryOffer)
        guard case .offer(let token, _, _, _) = await jobs.offer(input, device: "a", count: 2) else { return XCTFail() }
        let denied = await jobs.begin(item: input.item, consent: (token,input,"b")) { XCTFail() }
        XCTAssertEqual(denied, .failed(.changed))
        settings.translationFollowsDefault = true
        let switched = SummaryJobs.Input(item: input.item, version: input.version, title: input.title, digest: "d",
                                         service: settings.videoSummaryOffer)
        let differentAccount = await jobs.begin(item: input.item, consent: (token,switched,"a")) { XCTFail() }
        XCTAssertEqual(differentAccount, .failed(.changed))
        settings.translationFollowsDefault = false
        settings.translationModel = "Other"
        let other = SummaryJobs.Input(item: input.item, version: input.version, title: input.title, digest: "d",
                                      service: settings.videoSummaryOffer)
        let changed = await jobs.begin(item: input.item, consent: (token,other,"a")) { XCTFail() }
        XCTAssertEqual(changed, .failed(.changed))
        let running = await jobs.begin(item: input.item, consent: (token,input,"a")) { try await Task.sleep(for: .milliseconds(50)) }
        guard case .working(let id) = running else { return XCTFail() }
        let duplicate = await jobs.begin(item: input.item, consent: (token,input,"a")) { XCTFail() }
        XCTAssertEqual(duplicate, running)
        let upload = await jobs.begin(item: input.item, consent:nil) { XCTFail() }
        XCTAssertEqual(upload, .failed(.busy))
        for _ in 0..<100 {
            if await jobs.status(item: input.item, job: id) == .ready { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let again = await jobs.begin(item: input.item, consent: (token,input,"a")) { XCTFail() }
        XCTAssertEqual(again, .failed(.changed))
    }

    /// The optional loopback server speaks the Messages protocol on localhost.
    /// This test never loads user settings or reaches an external provider.
    func testPairedRequestCapturesFramesAndPersistsOnMac() async throws {
        guard let port = ProcessInfo.processInfo.environment["MOONGATE_SUMMARY_FIXTURE_PORT"].flatMap(UInt16.init) else {
            throw XCTSkip("Needs the loopback Messages fixture")
        }
        try await roundTrip(port: port)
    }

    func testUploadRejectsTextChangedAfterPhoneRevisionSnapshotWithSameCueTimes() async throws {
        let root = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sample.en.srt")
        let text = "1\n00:00:00,000 --> 00:00:01,000\nA\n\n2\n00:00:01,000 --> 00:00:02,000\nB\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        let artifact = try LibraryArtifact(role: .sourceSubtitle, relativePath: file.lastPathComponent, size: Int64(text.utf8.count))
        let version = LibraryVersion(number: 1, processing: .init(state: .completed, stage: .complete, progress: 1),
                                     artifacts: [artifact])
        let item = MoongateCore.LibraryItem(title: "Test", versions: [version])
        let bridge = FakeBridge()
        bridge.records = [HostLibraryRecord(item: item, files: [.init(artifact: artifact, url: file, root: root)])]
        let source = AppLibrarySource(bridge: bridge, hostName: "Test", fileIDSalt: Data(repeating: 5, count: 32),
                                      probe: MediaProbe(directory: nil))
        let original = try await source.subtitleSnapshot(itemID: item.id.uuidString)
        let revision = try original.subtitles.summaryRevision()
        let oldTrack = try XCTUnwrap(original.track)
        // Reprocess in place between reading the phone's revision and admitting the upload.
        try text.replacingOccurrences(of: "\nA\n", with: "\nC\n").write(to: file, atomically: true, encoding: .utf8)
        let updated = try await source.subtitleSnapshot(itemID: item.id.uuidString)
        let newTrack = try XCTUnwrap(updated.track)
        XCTAssertEqual(original.version, updated.version)
        XCTAssertEqual(oldTrack.document.cues.map(\.start), newTrack.document.cues.map(\.start))
        XCTAssertNotEqual(revision, try updated.subtitles.summaryRevision())
        XCTAssertNoThrow(try AppLibrarySource.importText(edition(), document: newTrack.document))

        let state = try await source.receiveSummary(edition(), revision: revision, snapshot: original)
        XCTAssertEqual(state, .failed(.changed))
        XCTAssertFalse(FileManager.default.fileExists(atPath: IllustratedSummary.url(beside: file).path))
    }

    func testBetaHostServesSavedSummariesAndSubtitlesButRefusesAllMinutesCommands() async throws {
        let bridge = FakeBridge()
        let source = AppLibrarySource(bridge: bridge, hostName: "Test", fileIDSalt: Data(repeating: 5, count: 32),
                                      probe: MediaProbe(directory: nil))
        XCTAssertFalse(HostFeatures.videoSummary)
        XCTAssertEqual(source.capabilities, Set(HostCapability.allCases).subtracting([.minutes]))
        let handler = RemoteRequestHandler(source: source, gate: PairingGate(store: MemoryDeviceStore([device])))
        let id = UUID().uuidString
        let requests: [RemoteRequest] = [
            .minutes(itemID: id, action: .inspect),
            .minutes(itemID: id, action: .progress(job: UUID())),
            .minutes(itemID: id, action: .generate(offer: UUID())),
            .minutes(itemID: id, action: .receive(revision: "stale", text: edition()))
        ]
        for request in requests {
            guard case .failure(let error) = await handler.handle(request, from: device.id) else {
                return XCTFail("A disabled feature reached the handler")
            }
            XCTAssertEqual(error.code, .unsupported)
        }
        // An unknown item reaches the read-only archive lookup, not a paid job.
        guard case .failure(let missing) = await handler.handle(.summary(itemID: id), from: device.id) else {
            return XCTFail("No saved summary exists for an unknown item")
        }
        XCTAssertEqual(missing.code, .notFound)
        // An unknown item must still reach the normal subtitle lookup.
        guard case .failure(let error) = await handler.handle(.subtitles(itemID: id), from: device.id) else {
            return XCTFail("Expected a missing item")
        }
        XCTAssertEqual(error.code, .notFound)
    }

    func testAHostThatAcceptsRequestsAnswersThemButStillTakesNoUpload() async throws {
        let source = AppLibrarySource(bridge: FakeBridge(), hostName: "Test", fileIDSalt: Data(repeating: 5, count: 32),
                                      probe: MediaProbe(directory: nil), acceptsSummaryRequests: true)
        XCTAssertEqual(source.capabilities, Set(HostCapability.allCases))
        let handler = RemoteRequestHandler(source: source, gate: PairingGate(store: MemoryDeviceStore([device])))
        let id = UUID().uuidString
        for (action, code) in [(SummaryAction.inspect, RemoteFailure.Code.notFound),
                               (.receive(revision: "r", text: edition()), .unsupported)] {
            guard case .failure(let error) = await handler.handle(.minutes(itemID: id, action: action), from: device.id) else {
                return XCTFail("\(action)")
            }
            XCTAssertEqual(error.code, code)
        }
    }

    func testOfflineImportNeedsNoProviderAndPreservesExistingEdition() async throws {
        try await roundTrip(port: nil)
    }

    private func roundTrip(port: UInt16?) async throws {
        guard let tool = ComponentLocator.standard.locate(.ffmpeg) else { throw XCTSkip("Requires ffmpeg") }
        let root = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = root.appendingPathComponent("video.mp4")
        let sub = root.appendingPathComponent("video.local-asr.en.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\nA\n\n2\n00:00:01,000 --> 00:00:02,000\nB\n".write(to: sub, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool.path)
        p.arguments = ["-nostdin","-v","error","-f","lavfi","-i","color=c=blue:s=320x180:d=3","-c:v","mpeg4",movie.path]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let artifacts = try [LibraryArtifact(role: .video, relativePath: movie.lastPathComponent, size: 300),
                             LibraryArtifact(role: .sourceSubtitle, relativePath: sub.lastPathComponent, size: 72)]
        let v = LibraryVersion(number: 1, processing: .init(state: .completed, stage: .complete, progress: 1), artifacts: artifacts)
        let item = MoongateCore.LibraryItem(title: "Test", versions: [v])
        let bridge = FakeBridge()
        bridge.records = [HostLibraryRecord(item: item, files: zip(artifacts,[movie,sub]).map {
            HostArtifactFile(artifact: $0, url: $1, root: root)
        })]
        if let port {
            var settings = Fixture.deepSeek()
            settings.translationEngine = .anthropicCompatible
            settings.translationBaseURL = "http://127.0.0.1:\(port)"
            settings.translationModel = "test"
            settings.translationAuthToken = UUID().uuidString
            bridge.defaults.settings = settings
        }
        // Exercise the retained exchange protocol with an explicitly enabled test host.
        let source = AppLibrarySource(bridge: bridge, hostName: "Test", fileIDSalt: Data(repeating: 5, count: 32),
                                      probe: MediaProbe(directory: nil), capabilities: Set(HostCapability.allCases))
        let handler = RemoteRequestHandler(source: source, gate: PairingGate(store: MemoryDeviceStore([device])))
        let id = item.id.uuidString
        func call(_ action: SummaryAction) async throws -> SummaryState {
            let request = RemoteRequest.minutes(itemID: id, action: action)
            let input = try RemoteJSON.decoder.decode(RemoteRequest.self, from: RemoteJSON.encoder.encode(request))
            guard case .json(let data) = await handler.handle(input, from: device.id) else { throw CocoaError(.fileReadUnknown) }
            return try RemoteJSON.decoder.decode(SummaryState.self, from: data)
        }
        let cues = try await source.subtitles(itemID: id)
        let upload = SummaryAction.receive(revision: try cues.summaryRevision(), text: edition())
        let job: SummaryState
        if port != nil {
            let offer = try await call(.inspect)
            guard case .offer(let token, _, "test", 2) = offer else { return XCTFail("\(offer)") }
            let forged = try await call(.generate(offer: UUID()))
            XCTAssertEqual(forged, .failed(.changed))
            job = try await call(.generate(offer: token))
        } else {
            let changed = try await call(.receive(revision: "wrong", text: edition()))
            XCTAssertEqual(changed, .failed(.changed))
            job = try await call(upload)
        }
        guard case .working(let key) = job else { return XCTFail("\(job)") }
        var state = job
        for _ in 0..<200 {
            try await Task.sleep(for: .milliseconds(50))
            state = try await call(.progress(job: key))
            if state != job { break }
        }
        guard state == .ready else { return XCTFail("\(state)") }
        let saved = try await source.summary(itemID: id)
        XCTAssertEqual(saved.cueCount, 2)
        XCTAssertFalse(saved.chapters.first?.jpeg.isEmpty ?? true)
        let before = try Data(contentsOf: IllustratedSummary.url(beside: sub))
        if port == nil {
            let repeated = try await call(upload)
            XCTAssertEqual(repeated, .ready)
            // A different timestamp within the same cue normalizes to the same chapter frame.
            let equivalent = try await call(.receive(revision: try cues.summaryRevision(), text: edition(frame: 0.8)))
            XCTAssertEqual(equivalent, .ready)
            let stale = try await call(.receive(revision: "wrong", text: edition()))
            XCTAssertEqual(stale, .failed(.changed))
            let invalid = try await call(.receive(revision: try cues.summaryRevision(), text: edition(second: 8)))
            XCTAssertEqual(invalid, .failed(.format))
        }
        let conflict = try await call(.receive(revision: try cues.summaryRevision(), text: edition(overview: "Different")))
        XCTAssertEqual(conflict, .failed(.conflict))
        XCTAssertEqual(try Data(contentsOf: IllustratedSummary.url(beside: sub)), before)
    }
}
