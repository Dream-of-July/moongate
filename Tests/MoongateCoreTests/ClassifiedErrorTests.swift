import XCTest
@testable import Moongate
@testable import MoongateCore

/// The three yt-dlp boundaries classify stderr once and throw a
/// `ClassifiedError` that carries today's error. Nothing a person sees may
/// change, and every place that matches on `MoongateError` must look through
/// the wrapper.
@MainActor
final class ClassifiedErrorTests: XCTestCase {
    private static let youtube = "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
    private static let bilibili = "https://www.bilibili.com/video/BV1GJ411x7h7"
    private static let other = "https://videos.example.org/watch/1234"

    private var logDirectory: URL!

    override func setUpWithError() throws {
        logDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoongateClassifiedError-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: logDirectory)
    }

    // MARK: The boundary decides the same error as before

    /// What the three call sites threw before: sign-in, then (sniff/analyze) risk
    /// control, then the stage's sentence; a sniff of another host fell back to the page.
    private func todayError(
        stderr: String, url: String, stage: FailureStage, hasCookies: Bool, deno: Bool
    ) -> MoongateError? {
        if let login = YtDlpEngine._testLoginRequired(stderr: stderr, url: url, hasCookies: hasCookies) {
            return login
        }
        if stage == .download {
            return .downloadFailed(YtDlpEngine._testFriendlyDownloadReason(stderrTail: stderr, denoInstalled: deno))
        }
        let host = URL(string: url)?.host ?? ""
        if let risk = YtDlpEngine._testRiskControlMessage(stderr: stderr, host: host) {
            return .analyzeFailed(risk)
        }
        if stage == .sniff, !YtDlpEngine._testIsNativeExtractorHost(host) { return nil }
        return .analyzeFailed(YtDlpEngine._testFriendlyAnalyzeMessage(stderr, denoInstalled: deno))
    }

    private func fixtures() throws -> [(name: String, text: String)] {
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures/stderr")
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".txt") }
            .sorted()
            .map { ($0, try String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8)) }
    }

    private func quietLog() -> DiagnosticLog {
        DiagnosticLog(directory: logDirectory, knownSecrets: { [] })
    }

    func testEveryFixtureThrowsTodaysErrorWrappedWithItsClassification() throws {
        let log = quietLog()
        for (name, stderr) in try fixtures() {
            for url in [Self.youtube, Self.bilibili, Self.other] {
                for stage in [FailureStage.sniff, .analyze, .download] {
                    for hasCookies in [false, true] {
                        for deno in [false, true] {
                            let label = "\(name) \(url) \(stage.rawValue) cookies \(hasCookies) deno \(deno)"
                            let expected = todayError(
                                stderr: stderr, url: url, stage: stage, hasCookies: hasCookies, deno: deno
                            )
                            let wrapped = YtDlpEngine.classifiedFailure(
                                stderr: stderr, url: url, stage: stage, hasCookies: hasCookies,
                                denoInstalled: { deno }, log: log, recent: RecentFailures()
                            )
                            guard let expected else {
                                XCTAssertNil(wrapped, label)
                                continue
                            }
                            let error = try XCTUnwrap(wrapped, label)
                            XCTAssertEqual(String(describing: error.legacy), String(describing: expected), label)
                            XCTAssertEqual(error.errorDescription, expected.errorDescription, label)
                            XCTAssertEqual(error.localizedDescription, expected.localizedDescription, label)
                            XCTAssertEqual(error.failure.stage, stage, label)
                            let classified = FailureClassifier.classify(
                                stderr: stderr, host: CookieSites.host(ofURLString: url) ?? "",
                                hasCookies: hasCookies, denoInstalled: deno, stage: stage
                            )
                            XCTAssertEqual(error.failure.kind, classified.kind, label)
                            if case .siteCookieRequired = expected {
                                XCTAssertEqual(error.failure.kind, .loginRequired, label)
                            }
                        }
                    }
                }
            }
        }
    }

    func testDenoIsAskedOnlyWhenTheStderrNamesARuntimeOrOutdatedCause() throws {
        var asked = 0
        let probe: () -> Bool = { asked += 1; return true }
        let all = try fixtures()
        let runtime = try XCTUnwrap(all.first { $0.name == "youtube-no-js-runtime.txt" }).text
        let network = try XCTUnwrap(all.first { $0.name == "dns-errno-8.txt" }).text
        _ = YtDlpEngine.classifiedFailure(
            stderr: network, url: Self.youtube, stage: .analyze, hasCookies: false,
            denoInstalled: probe, log: quietLog(), recent: RecentFailures()
        )
        XCTAssertEqual(asked, 0)
        _ = YtDlpEngine.classifiedFailure(
            stderr: runtime, url: Self.youtube, stage: .analyze, hasCookies: false,
            denoInstalled: probe, log: quietLog(), recent: RecentFailures()
        )
        XCTAssertEqual(asked, 1)
    }

    // MARK: Unwrapping

    func testUnwrappingHelpers() {
        let legacy = MoongateError.downloadFailed("下载失败")
        let failure = MoongateCore.Failure(kind: .network, stage: .download)
        let wrapped: Error = ClassifiedError(failure: failure, legacy: legacy)
        XCTAssertEqual(wrapped.moongateFailure, failure)
        XCTAssertEqual(String(describing: wrapped.legacyMoongateError), String(describing: Optional(legacy)))
        XCTAssertEqual(wrapped.localizedDescription, legacy.localizedDescription)

        let plain: Error = MoongateError.cancelled
        XCTAssertNil(plain.moongateFailure)
        if case .cancelled? = plain.legacyMoongateError {} else { XCTFail("plain error must unwrap to itself") }

        XCTAssertNil(CancellationError().legacyMoongateError)
        XCTAssertNil(CancellationError().moongateFailure)
    }

    func testLoginPromptAppearsForWrappedAndPlainErrors() {
        let login = MoongateError.siteCookieRequired(site: "youtube.com", url: Self.youtube, reason: "请登录")
        let wrapped = ClassifiedError(
            failure: MoongateCore.Failure(kind: .loginRequired, stage: .download, site: "youtube.com"),
            legacy: login
        )
        let expected = QueueManager.QueueLoginPrompt(site: "youtube.com", loginURL: URL(string: Self.youtube))
        XCTAssertEqual(QueueManager.loginPrompt(from: wrapped), expected)
        XCTAssertEqual(QueueManager.loginPrompt(from: login), expected)
        XCTAssertEqual(
            QueueManager.loginPrompt(from: ClassifiedError(
                failure: MoongateCore.Failure(kind: .loginRequired), legacy: .loginRequired("bilibili.com")
            )),
            QueueManager.QueueLoginPrompt(site: "bilibili.com", loginURL: nil)
        )
        XCTAssertNil(QueueManager.loginPrompt(from: ClassifiedError(
            failure: MoongateCore.Failure(kind: .network), legacy: .downloadFailed("网络")
        )))
    }

    func testNewDownloadIssueIsTheSameForWrappedAndPlainErrors() throws {
        func same(_ a: NewDownloadIssue, _ b: NewDownloadIssue, _ label: String) {
            XCTAssertEqual(a.url, b.url, label)
            XCTAssertEqual(a.host, b.host, label)
            XCTAssertEqual(a.title, b.title, label)
            XCTAssertEqual(a.reason, b.reason, label)
            XCTAssertEqual(a.detail, b.detail, label)
            XCTAssertEqual(a.kind, b.kind, label)
            XCTAssertEqual(a.recovery, b.recovery, label)
            XCTAssertEqual(a.keepsLink, b.keepsLink, label)
            XCTAssertEqual(a.componentProblem, b.componentProblem, label)
        }
        for (name, stderr) in try fixtures() {
            for stage in [FailureStage.sniff, .analyze] {
                for hasCookies in [false, true] {
                    guard let wrapped = YtDlpEngine.classifiedFailure(
                        stderr: stderr, url: Self.youtube, stage: stage, hasCookies: hasCookies,
                        denoInstalled: { true }, log: quietLog(), recent: RecentFailures()
                    ) else { continue }
                    let label = "\(name) \(stage.rawValue) \(hasCookies)"
                    let typed = ViewModel.newDownloadIssue(for: wrapped, urlString: Self.youtube, title: "T")
                    let plain = ViewModel.newDownloadIssue(for: wrapped.legacy, urlString: Self.youtube, title: "T")
                    if let text = LegacyTextFailureRouting.addCard(for: wrapped.legacy)?.withDownloaderTextInDetail() {
                        // The sentence the text routing made of it, now from the typed failure,
                        // with the downloader's own text moved to the detail.
                        XCTAssertEqual(
                            LegacyTextFailureRouting.AddCard(
                                kind: typed.kind, reason: typed.reason, detail: typed.detail, recovery: typed.recovery
                            ),
                            text,
                            label
                        )
                        XCTAssertEqual(typed.url, plain.url, label)
                        XCTAssertEqual(typed.host, plain.host, label)
                        XCTAssertEqual(typed.title, plain.title, label)
                        XCTAssertEqual(typed.keepsLink, plain.keepsLink, label)
                        XCTAssertEqual(typed.componentProblem, plain.componentProblem, label)
                    } else {
                        same(typed, plain, label)
                    }
                }
            }
        }
        let binary = ClassifiedError(
            failure: MoongateCore.Failure(kind: .componentMissing, component: .ytDlp),
            legacy: .binaryNotFound("yt-dlp")
        )
        same(
            ViewModel.newDownloadIssue(for: binary, urlString: Self.youtube, title: nil),
            ViewModel.newDownloadIssue(for: MoongateError.binaryNotFound("yt-dlp"), urlString: Self.youtube, title: nil),
            "binaryNotFound"
        )
    }

    func testBinaryNotFoundRepairLooksThroughTheWrapper() {
        let wrapped = ClassifiedError(
            failure: MoongateCore.Failure(kind: .componentMissing, component: .ytDlp),
            legacy: .binaryNotFound("yt-dlp")
        )
        XCTAssertEqual(DownloadComponentRepair.repair(for: wrapped, ffmpegMissing: { false }), .install)
    }

    // MARK: The queue end to end

    func testAQueueItemFailingWithAWrappedLoginErrorAsksToSignIn() async throws {
        let login = MoongateError.siteCookieRequired(site: "youtube.com", url: Self.youtube, reason: "需要登录")
        let wrapped = ClassifiedError(
            failure: MoongateCore.Failure(kind: .loginRequired, stage: .download, site: "youtube.com"),
            legacy: login
        )
        for error in [wrapped as Error, login as Error] {
            let queue = QueueManager(engine: FailingDownloadEngine(error: error))
            let id = queue.enqueue(
                info: failingVideoInfo(), request: failingRequest(), chineseMode: .off,
                settings: AppSettings(), startImmediately: true
            )
            let item = try await waitForFailure(id: id, in: queue)
            XCTAssertEqual(item.needsLogin, QueueManager.QueueLoginPrompt(site: "youtube.com", loginURL: URL(string: Self.youtube)))
            XCTAssertEqual(item.stage, .failed(login.localizedDescription))
        }
    }

    func testAQueueItemFailingWithAWrappedDownloadErrorKeepsTheShortReason() async throws {
        let legacy = MoongateError.downloadFailed("下载失败：网络连接不稳定或被中断。")
        let wrapped = ClassifiedError(failure: MoongateCore.Failure(kind: .network, stage: .download), legacy: legacy)
        for error in [wrapped as Error, legacy as Error] {
            let queue = QueueManager(engine: FailingDownloadEngine(error: error))
            let id = queue.enqueue(
                info: failingVideoInfo(), request: failingRequest(), chineseMode: .off,
                settings: AppSettings(), startImmediately: true
            )
            let item = try await waitForFailure(id: id, in: queue)
            XCTAssertNil(item.needsLogin)
            XCTAssertEqual(item.stage, .failed("下载失败：网络连接不稳定或被中断。"))
        }
    }

    // MARK: Logging

    func testEachClassifiedFailureIsLoggedRedactedWithTheHeldSecretsMasked() throws {
        let heldSecret = "fake-held-token-7Q2-not-real"
        let log = DiagnosticLog(directory: logDirectory, knownSecrets: { [heldSecret] })
        let recent = RecentFailures()
        let home = NSHomeDirectory()
        let stderr = """
        [debug] Command-line config: ['--cookies', '\(home)/Library/Application Support/x/cookies/youtube.txt']
        WARNING: request header Authorization: Bearer abcdefghijklmnop
        ERROR: [youtube] dQw4w9WgXcQ: Sign in to confirm you're not a bot. key=\(heldSecret)
        """
        let error = try XCTUnwrap(YtDlpEngine.classifiedFailure(
            stderr: stderr, url: Self.youtube, stage: .analyze, hasCookies: false,
            denoInstalled: { true }, log: log, recent: recent
        ))
        log.flush()
        let text = log.recentLines().joined(separator: "\n")
        XCTAssertTrue(text.contains("[failures]"), text)
        XCTAssertTrue(text.contains("kind=loginRequired stage=analyze site=youtube.com login=signIn"), text)
        XCTAssertTrue(text.contains("Sign in to confirm"), text)
        XCTAssertFalse(text.contains(heldSecret))
        XCTAssertFalse(text.contains("abcdefghijklmnop"))
        XCTAssertFalse(text.contains(home))
        XCTAssertEqual(recent.entries, [error.failure])
        XCTAssertFalse(String(describing: recent.entries).contains(heldSecret))
    }

    func testHeldSecretsAreMaskedEvenWithoutARuleThatWouldCatchThem() {
        let log = DiagnosticLog(knownSecrets: { ["plainword"] })
        log.info("value is plainword here", category: "test")
        log.flush()
        XCTAssertEqual(log.recentLines().count, 1)
        XCTAssertFalse(log.recentLines()[0].contains("plainword"))
        XCTAssertTrue(log.recentLines()[0].contains("[redacted]"))
    }

    func testTheAppKeepsTheHeldTokensInMemoryForRedaction() {
        var settings = AppSettings()
        settings.translationAuthToken = "fake-translation-token"
        settings.cloudASRAuthToken = "fake-cloud-token"
        XCTAssertEqual(Set(settings.credentialValues), ["fake-translation-token", "fake-cloud-token"])
        let secrets = DiagnosticSecrets()
        secrets.update(settings.credentialValues + ["", "  "])
        XCTAssertEqual(Set(secrets.current), ["fake-translation-token", "fake-cloud-token"])
    }
}

// MARK: - Doubles

private actor FailingDownloadEngine: DownloadEngine {
    let error: Error
    init(error: Error) { self.error = error }

    func resolveCandidates(for input: String) async throws -> [VideoCandidate] { [] }
    func analyze(url: String) async throws -> VideoInfo { throw error }
    func download(
        _ request: DownloadRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (DownloadProgress) -> Void
    ) async throws -> DownloadResult {
        throw error
    }
    func fetchSubtitleText(url: String, preferredLanguages: [String], control: TaskControlToken?) async throws -> String? { nil }
    nonisolated func invalidateInfoCache(for url: String) {}
}

private func failingVideoInfo() -> VideoInfo {
    VideoInfo(
        sourceURL: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        videoID: "classified-error-video",
        title: "Classified error fixture",
        durationText: nil,
        thumbnailURL: nil,
        uploader: nil,
        formats: [FormatChoice(id: "best", label: "Best")],
        subtitles: []
    )
}

private func failingRequest() -> DownloadRequest {
    DownloadRequest(
        url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        videoID: "classified-error-video",
        formatID: "best",
        subtitleLangs: [],
        autoSubtitleLangs: [],
        destinationDirectory: FileManager.default.temporaryDirectory,
        outputFormat: .original
    )
}

@MainActor
private func waitForFailure(id: UUID, in queue: QueueManager) async throws -> QueueManager.QueueItem {
    for _ in 0 ..< 300 {
        if let item = queue.items.first(where: { $0.id == id }), case .failed = item.stage {
            return item
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("Timed out waiting for the item to fail")
    throw CancellationError()
}
