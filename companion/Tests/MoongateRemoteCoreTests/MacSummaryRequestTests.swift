import Foundation
@testable import MoongateRemoteCore
import XCTest

@MainActor
final class MacSummaryRequestTests: XCTestCase {
    /// A Mac that answers from a script. No network, no model.
    @MainActor
    private final class Script {
        var sent: [SummaryAction] = []
        var pending: MacSummaryRequest.Pending?
        var answers: [() throws -> SummaryState] = []
        var hold: CheckedContinuation<Void, Never>?
        var holds = false

        var memory: MacSummaryRequest.Memory { .init(read: { self.pending }, write: { self.pending = $0 }) }

        func send(_ action: SummaryAction) async throws -> SummaryState {
            sent.append(action)
            if holds { await withCheckedContinuation { hold = $0 } }
            guard !answers.isEmpty else { throw URLError(.timedOut) }
            return try answers.removeFirst()()
        }

        var paidRequests: Int { sent.filter { if case .generate = $0 { true } else { false } }.count }
    }

    private let offerID = UUID(), job = UUID()
    private var offer: SummaryState { .offer(id: offerID, service: "DeepSeek", model: "test", count: 12) }
    private var shown: MacSummaryRequest.Offer { .init(id: offerID, service: "DeepSeek", model: "test", lines: 12) }
    private func request() -> MacSummaryRequest { MacSummaryRequest(pause: { await Task.yield() }) }

    func testAskingShowsTheOfferAndOnlyAYesStartsTheJob() async {
        let mac = Script(), request = request()
        mac.answers = [{ self.offer }]
        await request.prepare(memory: mac.memory, send: mac.send)
        XCTAssertEqual(request.phase, .offer(shown))
        XCTAssertEqual(mac.sent, [.inspect])
        XCTAssertNil(mac.pending)

        mac.answers = [{ .working(self.job) }, { .working(self.job) }, { .ready }]
        await request.confirm(shown, memory: mac.memory, send: mac.send)
        XCTAssertEqual(request.phase, .finished)
        XCTAssertEqual(mac.sent, [.inspect, .generate(offer: offerID), .progress(job: job), .progress(job: job)])
        XCTAssertNil(mac.pending)
    }

    func testRepeatedTapsSendOneYes() async {
        let mac = Script(), request = request()
        mac.answers = [{ self.offer }]
        await request.prepare(memory: mac.memory, send: mac.send)
        mac.holds = true
        mac.answers = [{ .working(self.job) }, { .ready }]
        let first = Task { await request.confirm(self.shown, memory: mac.memory, send: mac.send) }
        while mac.hold == nil { await Task.yield() }
        XCTAssertEqual(request.phase, .starting)
        XCTAssertEqual(mac.pending, .sent, "Remembered before the answer, in case it never comes.")
        await request.confirm(shown, memory: mac.memory, send: mac.send)
        await request.prepare(memory: mac.memory, send: mac.send)
        XCTAssertEqual(mac.sent.count, 2)
        mac.holds = false
        mac.hold?.resume()
        await first.value
        XCTAssertEqual(mac.paidRequests, 1)
        XCTAssertEqual(request.phase, .finished)
    }

    func testAnUnknownOfferIsNeverConfirmed() async {
        let mac = Script(), request = request()
        await request.confirm(shown, memory: mac.memory, send: mac.send)
        XCTAssertEqual(mac.sent, [])
        XCTAssertEqual(request.phase, .idle)
    }

    func testALostAnswerToAYesIsAskedAboutAndNeverSentAgain() async {
        let mac = Script(), request = request()
        mac.answers = [{ self.offer }, { throw URLError(.networkConnectionLost) }]
        await request.prepare(memory: mac.memory, send: mac.send)
        await request.confirm(shown, memory: mac.memory, send: mac.send)
        XCTAssertEqual(request.phase, .failed(.interrupted(mayBeRunning: true)))
        XCTAssertEqual(mac.pending, .sent)
        // 重试 finds the job the Mac did start.
        mac.answers = [{ .working(self.job) }, { .ready }]
        await request.prepare(memory: mac.memory, send: mac.send)
        XCTAssertEqual(request.phase, .finished)
        XCTAssertEqual(mac.paidRequests, 1)
    }

    func testLeavingAndComingBackPicksUpTheSameJob() async {
        let mac = Script(), first = request()
        mac.answers = [{ self.offer }]
        await first.prepare(memory: mac.memory, send: mac.send)
        mac.answers = [{ .working(self.job) }]
        mac.holds = false
        let page = Task { await first.confirm(self.shown, memory: mac.memory, send: { action in
            if case .progress = action { try await Task.sleep(for: .seconds(60)) }
            return try await mac.send(action)
        }) }
        while mac.pending != .job(job) { await Task.yield() }
        page.cancel()
        first.reset()
        await page.value
        XCTAssertEqual(first.phase, .idle)
        XCTAssertEqual(mac.pending, .job(job))

        let second = request()
        mac.answers = [{ .working(self.job) }, { .ready }]
        await second.resume(memory: mac.memory, send: mac.send)
        XCTAssertEqual(second.phase, .finished)
        XCTAssertEqual(mac.paidRequests, 1)
        XCTAssertNil(mac.pending)
    }

    func testAFailureThatHappenedWhileAwayIsReported() async {
        let mac = Script(), request = request()
        mac.pending = .job(job)
        mac.answers = [{ .failed(.image) }]
        await request.resume(memory: mac.memory, send: mac.send)
        XCTAssertEqual(request.phase, .failed(.mac(.image)))
        XCTAssertNil(mac.pending)
    }

    func testAJobTheMacForgotIsNotOfferedOrStartedByItself() async {
        let mac = Script(), request = request()
        mac.pending = .job(job)
        mac.answers = [{ .failed(.changed) }, { self.offer }]
        await request.resume(memory: mac.memory, send: mac.send)
        XCTAssertEqual(request.phase, .failed(.unfinished))
        XCTAssertEqual(mac.sent, [.progress(job: job), .inspect])
        XCTAssertNil(mac.pending)
    }

    func testNothingPendingMeansNothingIsAsked() async {
        let mac = Script(), request = request()
        await request.resume(memory: mac.memory, send: mac.send)
        XCTAssertEqual(mac.sent, [])
        XCTAssertEqual(request.phase, .idle)
    }

    func testAnExistingSummaryIsReadInsteadOfOffered() async {
        for state in [SummaryState.ready, .failed(.conflict)] {
            let mac = Script(), request = request()
            mac.answers = [{ state }]
            await request.prepare(memory: mac.memory, send: mac.send)
            XCTAssertEqual(request.phase, .finished)
            XCTAssertEqual(mac.paidRequests, 0)
        }
    }

    func testTypedRefusalsAreNotNetworkProblems() async {
        let cases: [(RemoteFailure.Code, MacSummaryRequest.Problem)] = [
            (.notPaired, .notPaired), (.unsupported, .unsupported), (.notFound, .missing),
        ]
        for (code, problem) in cases {
            let mac = Script(), request = request()
            mac.answers = [{ self.offer }, { throw RemoteFailure(code, "检查 Wi-Fi") }]
            await request.prepare(memory: mac.memory, send: mac.send)
            await request.confirm(shown, memory: mac.memory, send: mac.send)
            XCTAssertEqual(request.phase, .failed(problem))
            XCTAssertNil(mac.pending, "The Mac refused, so no job of ours is running.")
            for word in ["网络", "Wi", "连接"] { XCTAssertFalse(problem.message.contains(word)) }
        }
        let mac = Script(), request = request()
        await request.prepare(memory: mac.memory, send: mac.send)
        XCTAssertEqual(request.phase, .failed(.interrupted(mayBeRunning: false)))
    }

    func testAnAnswerForAnotherPairingOrVideoIsDropped() async {
        let mac = Script(), request = request()
        mac.holds = true
        mac.answers = [{ self.offer }]
        let old = Task { await request.prepare(memory: mac.memory, send: mac.send) }
        while mac.hold == nil { await Task.yield() }
        request.reset()
        mac.hold?.resume()
        await old.value
        XCTAssertEqual(request.phase, .idle)

        let changed = self.request()
        mac.holds = false
        mac.answers = [{ throw CancellationError() }]
        await changed.prepare(memory: mac.memory, send: mac.send)
        XCTAssertEqual(changed.phase, .idle)
    }

    func testAskingIsSeparateFromUploadingAndNeedsAPairedPhone() async {
        XCTAssertEqual(BetaFeatures.summaryRequests, BetaFeatures.capabilities.union([.minutes]))
        XCTAssertFalse(BetaFeatures.expectedCapabilities.contains(.minutes), "An older Mac is not told to update for this.")
        let source = FakeSource()
        source.capabilities = BetaFeatures.summaryRequests
        let handler = RemoteRequestHandler(source: source, gate: PairingGate(store: MemoryDeviceStore()))
        guard case .failure(let failure) = await handler.handle(.minutes(itemID: "i", action: .inspect), from: "stranger") else {
            return XCTFail()
        }
        XCTAssertEqual(failure.code, .notPaired)
    }

    // MARK: 旧存档的章节关系图

    private func edition(_ relations: [RemoteSummary.Relation], chapters: [String] = ["开头", "结论"]) -> RemoteSummary {
        .init(cueCount: 2, overview: "概览", relations: relations, chapters: chapters.map {
            .init(title: $0, lead: "", seconds: 0, jpeg: Data(), frameSeconds: 0, paragraphs: [], relations: [])
        })
    }

    func testOnlyTheProvenChapterListIsHidden() throws {
        func link(_ to: String, from: String = "视频", label: String = "", evidence: RemoteSummary.CueReference? = nil) -> RemoteSummary.Relation {
            .init(from: from, label: label, to: to, evidence: evidence)
        }
        let cue = try XCTUnwrap(RemoteSummary.CueReference(index: 0, cues: [.init(start: 0, end: 1, original: "A")]))
        XCTAssertTrue(edition([link("开头"), link("结论")]).onlyRepeatsChapterTitles(videoTitle: "视频"))
        let long = String(repeating: "长", count: 80)
        XCTAssertTrue(edition([link("开头", from: String(long.prefix(60))), link("结论", from: String(long.prefix(60)))])
            .onlyRepeatsChapterTitles(videoTitle: long))

        XCTAssertFalse(edition([link("开头"), link("结论")]).onlyRepeatsChapterTitles(videoTitle: "改过名的视频"))
        let shown: [[RemoteSummary.Relation]] = [
            [link("结论"), link("开头")], [link("开头")], [],
            [link("开头"), link("结论"), link("别的")],
            [link("开头", label: "包含"), link("结论")],
            [link("开头", evidence: cue), link("结论")],
            [link("开头"), link("结论", from: "开头")],
        ]
        for relations in shown {
            XCTAssertFalse(edition(relations).onlyRepeatsChapterTitles(videoTitle: "视频"), "\(relations)")
        }
        XCTAssertFalse(edition([link("开头")], chapters: ["开头"]).onlyRepeatsChapterTitles(videoTitle: "视频"))
    }
}
