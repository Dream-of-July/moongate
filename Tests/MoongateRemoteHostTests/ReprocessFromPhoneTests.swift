import Foundation
import MoongateCore
import MoongateRemoteCore
@testable import MoongateRemoteHost
import XCTest

/// 重新处理 from the phone, on the host's side: when it is offered, how the
/// phone's choices reach the app, the refusals, and the paid yes.
@MainActor
final class ReprocessFromPhoneTests: XCTestCase {
    private var bridge: FakeBridge!
    private var source: AppLibrarySource!
    private let itemID = UUID()

    override func setUp() async throws {
        bridge = FakeBridge()
        source = AppLibrarySource(bridge: bridge, hostName: "Test Mac", fileIDSalt: Data(repeating: 3, count: 32), probe: MediaProbe(directory: nil))
    }

    private func failure(_ work: () async throws -> Void) async -> RemoteFailure? {
        do {
            try await work()
            return nil
        } catch let failure as RemoteFailure {
            return failure
        } catch {
            XCTFail("unexpected \(error)")
            return nil
        }
    }

    private var noYes: ReprocessApproval { { _, _ in } }

    private func defaults(unavailable: HostReprocessRefusal? = nil) -> HostReprocessDefaults {
        HostReprocessDefaults(
            choice: HostReprocessChoice(
                output: .burnIn, targetLanguage: "zh-Hans", resolution: nil, format: .original,
                subtitleStyle: .chineseOnly, recognition: .local
            ),
            languages: [.init(code: "zh-Hans", name: "简体中文"), .init(code: "en", name: "英语")],
            keepsCurrentQuality: true,
            offersUntranslatedFile: false,
            unavailable: unavailable
        )
    }

    // MARK: Options

    func testTheOptionsAreTheSheetsOwn() async throws {
        bridge.reprocessDefaultsByItem[itemID] = defaults()
        let options = try await source.reprocessOptions(itemID: itemID.uuidString, device: Fixture.device)
        XCTAssertEqual(options.current, RemoteReprocessRequest(
            itemID: itemID.uuidString, output: .burnIn, targetLanguage: "zh-Hans", resolution: nil,
            format: .original, subtitleStyle: .translationOnly, recognition: .local
        ))
        XCTAssertEqual(options.languages.map(\.code), ["zh-Hans", "en"])
        XCTAssertEqual(options.resolutions, DownloadResolution.allCases.map(\.rawValue))
        XCTAssertTrue(options.keepsCurrentQuality)
        XCTAssertEqual(options.formats, RemoteReprocessRequest.Format.allCases)
        XCTAssertFalse(options.offersUntranslatedFile)
    }

    func testOptionsForAVideoTheMacWouldNotReprocessSayWhy() async {
        bridge.reprocessDefaultsByItem[itemID] = defaults(unavailable: .busy)
        let busy = await failure { _ = try await self.source.reprocessOptions(itemID: self.itemID.uuidString, device: Fixture.device) }
        XCTAssertEqual(busy, RemoteFailure(.refused, "这个视频正在处理，处理完再试"))

        let gone = await failure { _ = try await self.source.reprocessOptions(itemID: UUID().uuidString, device: Fixture.device) }
        XCTAssertEqual(gone?.code, .notFound)
        let garbage = await failure { _ = try await self.source.reprocessOptions(itemID: "not-a-uuid", device: Fixture.device) }
        XCTAssertEqual(garbage?.code, .notFound)
    }

    // MARK: Starting

    func testTheChoicesReachTheAppInItsOwnTerms() async throws {
        let request = RemoteReprocessRequest(
            itemID: itemID.uuidString, output: .burnIn, targetLanguage: "en", resolution: "1080p",
            format: .mp4H265, subtitleStyle: .translationOnly, recognition: .cloud
        )
        let reply = try await source.reprocess(request, device: Fixture.device, approve: noYes)
        XCTAssertEqual(reply, ReprocessReply(itemID: itemID.uuidString))
        XCTAssertEqual(bridge.reprocessed.map(\.0), [itemID])
        XCTAssertEqual(bridge.reprocessed.first?.1, HostReprocessChoice(
            output: .burnIn, targetLanguage: "en", resolution: .upTo1080p, format: .mp4H265,
            subtitleStyle: .chineseOnly, recognition: .cloud
        ))
    }

    func testVideoOnlyCarriesNoLanguageAndKeepMeansNil() async throws {
        let request = RemoteReprocessRequest(itemID: itemID.uuidString, output: .videoOnly, targetLanguage: "zh-Hans")
        _ = try await source.reprocess(request, device: Fixture.device, approve: noYes)
        XCTAssertEqual(bridge.reprocessed.first?.1, HostReprocessChoice(output: .videoOnly, targetLanguage: nil))
    }

    func testAQualityTheMacDoesNotKnowIsABadRequest() async {
        let request = RemoteReprocessRequest(itemID: itemID.uuidString, output: .videoOnly, targetLanguage: nil, resolution: "8k")
        let refused = await failure { _ = try await self.source.reprocess(request, device: Fixture.device, approve: self.noYes) }
        XCTAssertEqual(refused?.code, .badRequest)
        XCTAssertTrue(bridge.reprocessed.isEmpty)
    }

    func testARefusalComesWithWhatToDo() async {
        let request = RemoteReprocessRequest(itemID: itemID.uuidString, output: .burnIn, targetLanguage: "zh-Hans")
        for refusal: HostReprocessRefusal in [.busy, .needsBurner, .cloudRecognitionNotSetUp, .translationNotSetUp, .noChange] {
            bridge.reprocessRefusal = refusal
            let refused = await failure { _ = try await self.source.reprocess(request, device: Fixture.device, approve: self.noYes) }
            XCTAssertEqual(refused, RemoteFailure(.refused, refusal.message), "\(refusal)")
        }
        bridge.reprocessRefusal = .gone
        let gone = await failure { _ = try await self.source.reprocess(request, device: Fixture.device, approve: self.noYes) }
        XCTAssertEqual(gone?.code, .notFound)
        XCTAssertTrue(bridge.reprocessed.isEmpty)
    }

    func testRefusalsArePlainChinese() {
        let all: [HostReprocessRefusal] = [
            .gone, .busy, .noVideo, .libraryUnavailable, .retiming, .noChange, .needsOriginalLink, .needsBurner,
            .cloudRecognitionNotSetUp, .translationNotSetUp, .screenshotConsentNeeded, .unsupportedChoice, .failed(nil),
        ]
        for refusal in all {
            XCTAssertFalse(refusal.message.isEmpty)
            XCTAssertFalse(refusal.message.contains("付费"), refusal.message)
            XCTAssertFalse(refusal.message.hasSuffix("。"), refusal.message)
        }
        XCTAssertEqual(HostReprocessRefusal.failed("视频文件不见了。").message, "视频文件不见了")
        XCTAssertEqual(HostReprocessRefusal.failed("").message, HostReprocessRefusal.failed(nil).message)
    }

    func testAPaidPassStartsOnlyWithTheYesToEveryStep() async throws {
        bridge.reprocessCost = PaidStepPlanner.Plan(steps: [.translation], service: "DeepSeek")
        let request = RemoteReprocessRequest(itemID: itemID.uuidString, output: .subtitleFile, targetLanguage: "en")

        let asked = await failure { _ = try await self.source.reprocess(request, device: Fixture.device, approve: self.noYes) }
        XCTAssertEqual(asked?.code, .needsPaidConfirmation)
        XCTAssertEqual(asked?.paidSteps, [.translation])
        XCTAssertEqual(asked?.paidService, "DeepSeek")

        let otherService = request.confirming(steps: [.translation], service: "OpenAI")
        let again = await failure { _ = try await self.source.reprocess(otherService, device: Fixture.device, approve: self.noYes) }
        XCTAssertEqual(again?.code, .needsPaidConfirmation)
        XCTAssertTrue(bridge.reprocessed.isEmpty, "Nothing starts without the yes")

        _ = try await source.reprocess(request.confirming(steps: [.translation], service: "DeepSeek"), device: Fixture.device, approve: noYes)
        XCTAssertEqual(bridge.reprocessed.count, 1)
    }

    func testTheHandlersNoStopsAFreeLookingPassToo() async {
        // Whatever the request says, the handler's rule has the last word.
        let request = RemoteReprocessRequest(itemID: itemID.uuidString, output: .videoOnly, targetLanguage: nil)
        let stopped = await failure {
            _ = try await self.source.reprocess(request, device: Fixture.device) { _, _ in
                throw RemoteFailure(.needsPaidConfirmation, "no")
            }
        }
        XCTAssertEqual(stopped?.code, .needsPaidConfirmation)
        XCTAssertTrue(bridge.reprocessed.isEmpty)
    }

    func testThroughTheHandlerAPaidPassAsksThenStarts() async throws {
        bridge.reprocessCost = PaidStepPlanner.Plan(steps: [.cloudRecognition, .translation], service: "Groq、DeepSeek")
        let gate = PairingGate(store: MemoryDeviceStore())
        let handler = RemoteRequestHandler(source: source, gate: gate)
        let code = gate.openWindow().code
        _ = await handler.handle(.pair(PairRequest(code: code, deviceName: "Phone", deviceModel: "iPhone")), from: "phone")

        let request = RemoteReprocessRequest(itemID: itemID.uuidString, output: .burnIn, targetLanguage: "zh-Hans", recognition: .cloud)
        guard case let .failure(asked) = await handler.handle(.reprocess(request), from: "phone") else {
            return XCTFail("a paid pass must ask first")
        }
        XCTAssertEqual(asked.paidSteps, [.cloudRecognition, .translation])
        XCTAssertTrue(bridge.reprocessed.isEmpty)

        let confirmed = request.confirming(steps: asked.paidSteps ?? [], service: asked.paidService)
        guard case .json = await handler.handle(.reprocess(confirmed), from: "phone") else {
            return XCTFail("the confirmed pass starts")
        }
        XCTAssertEqual(bridge.reprocessed.count, 1)
    }

    func testTheMacOffersReprocessingToPhonesThatKnowIt() {
        XCTAssertTrue(source.capabilities.contains(.reprocess))
    }
}

/// What a new pass pays for, from the plan's steps and the options.
final class ReprocessPaidPlanTests: XCTestCase {
    private let previous = LibraryProcessingConfiguration(subtitleMode: "burnIn", subtitleSource: "localASR", targetLanguage: "zh-Hans")

    private func plan(_ steps: [ReprocessStep], _ configuration: LibraryProcessingConfiguration, _ settings: AppSettings) -> PaidStepPlanner.Plan {
        PaidStepPlanner.reprocess(steps: steps, configuration: configuration, previous: previous, settings: settings)
    }

    func testTranslatingAgainWithAPaidServiceIsPaid() {
        var english = previous
        english.targetLanguage = "en"
        XCTAssertEqual(plan([.translate, .burn], english, Fixture.deepSeek()), PaidStepPlanner.Plan(steps: [.translation], service: "DeepSeek"))
        XCTAssertEqual(plan([.translate, .burn], english, Fixture.apple()), .free)
    }

    func testBurningOrConvertingAgainIsFree() {
        var style = previous
        style.subtitleStyle = "chineseOnly"
        XCTAssertEqual(plan([.burn], style, Fixture.deepSeek()), .free)
        var format = previous
        format.outputFormat = "mkv"
        XCTAssertEqual(plan([.transcode, .burn], format, Fixture.deepSeek()), .free)
    }

    func testRecognizingInTheCloudIsPaid() {
        var cloud = previous
        cloud.subtitleSource = "cloudASR"
        var settings = Fixture.apple()
        settings.cloudASRBaseURL = "https://api.groq.com/openai/v1"
        let paid = plan([.transcribe, .translate, .burn], cloud, settings)
        XCTAssertEqual(paid.steps, [.cloudRecognition])
        XCTAssertEqual(paid.service, "Groq")
        let both = plan([.transcribe, .translate, .burn], cloud, { var s = Fixture.deepSeek(); s.cloudASRBaseURL = settings.cloudASRBaseURL; return s }())
        XCTAssertEqual(both, PaidStepPlanner.Plan(steps: [.cloudRecognition, .translation], service: "Groq、DeepSeek"))
    }

    func testCloudRecognitionFollowsHowThePassPicksItsSubtitles() {
        var cloud = previous
        cloud.subtitleSource = "cloudASR"
        // Recognizing again.
        XCTAssertTrue(PaidStepPlanner.reprocessRecognizesInCloud(steps: [.transcribe, .burn], configuration: cloud, previous: previous))
        // Burning the finished subtitles again, from a version already cloud-made.
        var cloudBefore = previous
        cloudBefore.subtitleSource = "cloudASR"
        XCTAssertFalse(PaidStepPlanner.reprocessRecognizesInCloud(steps: [.burn], configuration: cloud, previous: cloudBefore))
        // Only the video changes, nothing is subtitled again.
        var videoOnly = cloud
        videoOnly.subtitleMode = "off"
        XCTAssertFalse(PaidStepPlanner.reprocessRecognizesInCloud(steps: [.transcode], configuration: videoOnly, previous: cloudBefore))
        // Not asked for: never the cloud.
        XCTAssertFalse(PaidStepPlanner.reprocessRecognizesInCloud(steps: [.transcribe, .translate], configuration: previous, previous: previous))
    }

    func testTranslationExtrasCountOnlyForATranslatedResult() {
        var settings = Fixture.deepSeek()
        settings.screenTextEnabled = true
        var original = previous
        original.subtitleMode = "burnOriginal"
        XCTAssertEqual(plan([.burn], original, settings), .free)
        XCTAssertEqual(plan([.burn], previous, settings).steps, [.screenText])
    }
}

final class SnapshotReprocessFlagTests: XCTestCase {
    private func record(state: LibraryItemState, artifacts: [LibraryArtifact], live: ProcessingSummary? = nil) -> HostLibraryRecord {
        let processing = ProcessingSummary(
            state: state, stage: .complete, progress: 1,
            configuration: LibraryProcessingConfiguration(subtitleMode: "srtOnly", targetLanguage: "zh-Hans"),
            updatedAt: Date(timeIntervalSince1970: 10)
        )
        let version = LibraryVersion(number: 1, processing: processing, artifacts: artifacts, createdAt: Date(timeIntervalSince1970: 5))
        let item = MoongateCore.LibraryItem(
            id: UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!, title: "Video",
            source: LibrarySourceDescriptor(urlString: "https://www.youtube.com/watch?v=x"),
            versions: [version], createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2)
        )
        return HostLibraryRecord(item: item, live: live)
    }

    func testAFinishedVideoCanBeProcessedAgain() throws {
        let video = try LibraryArtifact(role: .video, relativePath: "v.mp4", size: 10)
        let burned = try LibraryArtifact(role: .renderedVideo, relativePath: "b.mp4", size: 10)
        let subtitle = try LibraryArtifact(role: .translatedSubtitle, relativePath: "v.zh-Hans.srt", size: 1)
        XCTAssertTrue(SnapshotMapper.canReprocess(record(state: .completed, artifacts: [video, subtitle])))
        XCTAssertTrue(SnapshotMapper.canReprocess(record(state: .failed, artifacts: [burned])))
        XCTAssertFalse(SnapshotMapper.canReprocess(record(state: .completed, artifacts: [subtitle])), "No video to work from")
        XCTAssertEqual(SnapshotMapper.item(record(state: .completed, artifacts: [video]), files: [], duration: nil, task: nil).canReprocess, true)
    }

    func testNotWhileATaskWorksOnIt() throws {
        let video = try LibraryArtifact(role: .video, relativePath: "v.mp4", size: 10)
        let running = ProcessingSummary(
            state: .translating, stage: .translate, progress: 0.3,
            configuration: LibraryProcessingConfiguration(), updatedAt: Date(timeIntervalSince1970: 20)
        )
        let busy = record(state: .completed, artifacts: [video], live: running)
        XCTAssertFalse(SnapshotMapper.canReprocess(busy))
        XCTAssertFalse(SnapshotMapper.canReprocess(record(state: .queued, artifacts: [video])))
        XCTAssertEqual(SnapshotMapper.item(busy, files: [], duration: nil, task: nil).canReprocess, false)
        // The phone refetches when it flips.
        XCTAssertNotEqual(SnapshotMapper.revision([busy]), SnapshotMapper.revision([record(state: .completed, artifacts: [video])]))
    }
}
