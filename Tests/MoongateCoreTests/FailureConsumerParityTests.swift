import XCTest
import MoongateMobileCore
@testable import Moongate
@testable import MoongateCore

/// Every consumer now reads the classified `Failure` first and falls back to
/// the text only without one. For every input the typed path must give the
/// same repair action and the same kind as the text path did.
@MainActor
final class FailureConsumerParityTests: XCTestCase {
    private static let urls = [
        "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        "https://www.bilibili.com/video/BV1GJ411x7h7",
        "https://media.example.net/clips/intro.mp4",
    ]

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

    private let log = DiagnosticLog(knownSecrets: { [] })

    /// The queue's `.failed` text for an error (QueueManager.shortReason).
    private func shortReason(_ error: MoongateError) -> String {
        switch error {
        case .translateFailed(let r), .burnFailed(let r), .downloadFailed(let r): return r
        default: return error.localizedDescription
        }
    }

    /// QueueManager.componentRepair before the typed failure existed.
    private func textQueueRepair(
        reason: String, problem: ComponentProblem?, ffmpegMissing: Bool
    ) -> DownloadComponentRepair? {
        let kind = LinkFailureClassifier.classify(diagnostic: reason)
        if let problem, kind == .componentMissing { return DownloadComponentRepair.repair(for: problem) }
        return DownloadComponentRepair.repair(kind: kind, text: reason, ffmpegMissing: { ffmpegMissing })
    }

    private func inEveryLanguage(_ body: () throws -> Void) rethrows {
        let saved = CoreL10n.language
        defer { CoreL10n.setLanguage(saved) }
        for language in ResolvedLanguage.allCases {
            CoreL10n.setLanguage(language)
            try body()
        }
    }

    // MARK: Download failures (queue, library list, auto repair)

    func testDownloadFailuresGiveTheSameRepairAndKindTypedAndByText() throws {
        let all = try fixtures()
        try inEveryLanguage {
            for (name, stderr) in all {
                for url in Self.urls {
                    for hasCookies in [false, true] {
                        for deno in [false, true] {
                            let wrapped = try XCTUnwrap(YtDlpEngine.classifiedFailure(
                                stderr: stderr, url: url, stage: .download, hasCookies: hasCookies,
                                denoInstalled: { deno }, log: log, recent: RecentFailures()
                            ))
                            let reason = shortReason(wrapped.legacy)
                            let needsLogin = QueueManager.loginPrompt(from: wrapped) != nil
                            let label = "\(name) \(url) cookies \(hasCookies) deno \(deno) \(CoreL10n.language)"
                            for ffmpegMissing in [false, true] {
                                // The auto repair after a failed download.
                                XCTAssertEqual(
                                    DownloadComponentRepair.repair(for: wrapped, reason: reason, ffmpegMissing: { ffmpegMissing }),
                                    DownloadComponentRepair.repair(for: wrapped.legacy, reason: reason, ffmpegMissing: { ffmpegMissing }),
                                    label
                                )
                                // The fix action of the failed item.
                                XCTAssertEqual(
                                    DownloadComponentRepair.repair(for: wrapped.failure, ffmpegMissing: { ffmpegMissing }),
                                    textQueueRepair(reason: reason, problem: nil, ffmpegMissing: ffmpegMissing),
                                    label
                                )
                            }
                            // The kind the library list and its action use.
                            let textKind = LibraryWorkspaceModel.liveFailureKind(raw: reason, needsLogin: needsLogin, failure: nil)
                            let typedKind = LibraryWorkspaceModel.liveFailureKind(
                                raw: reason, needsLogin: needsLogin, failure: wrapped.failure
                            )
                            XCTAssertEqual(typedKind, textKind, label)
                            for state in [LibraryItemState.failed, .needsAttention] {
                                XCTAssertEqual(
                                    Failure.kind(state: state, attention: nil, linkFailure: typedKind, failure: wrapped.failure.kind),
                                    Failure.kind(state: state, attention: nil, linkFailure: textKind),
                                    label
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Library record (list label and action, live and after a restart)

    /// The library record a failed download leaves: with the typed failure riding
    /// along, the label and action it resolves to are the ones the status text gave.
    func testALibraryRecordOfADownloadFailureShowsTheSameKindAndActionAsItsText() throws {
        let all = try fixtures()
        let occurredAt = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try inEveryLanguage {
            for (name, stderr) in all {
                for url in Self.urls {
                    for deno in [false, true] {
                        let wrapped = try XCTUnwrap(YtDlpEngine.classifiedFailure(
                            stderr: stderr, url: url, stage: .download, hasCookies: false,
                            denoInstalled: { deno }, log: log, recent: RecentFailures()
                        ))
                        let status = CoreL10n.t(L.Queue.failedWithReason, shortReason(wrapped.legacy))
                        let loginSite = QueueManager.loginPrompt(from: wrapped)?.site
                        for (local, cloud) in [(false, false), (true, false), (false, true)] {
                            let label = "\(name) \(url) deno \(deno) local \(local) cloud \(cloud) \(CoreL10n.language)"
                            let attention = try XCTUnwrap(ProcessingAttentionClassifier.classify(
                                state: .failed, stage: .recovery, statusText: status, loginSite: loginSite,
                                usesLocalRecognition: local, usesCloudRecognition: cloud,
                                occurredAt: occurredAt, failure: wrapped.failure
                            ), label)
                            XCTAssertNotNil(attention.currentFailure, label)
                            XCTAssertEqual(attention.resolvedKind, attention.kind, label)
                            XCTAssertEqual(attention.resolvedPrimaryAction, attention.primaryAction, label)
                            // After a restart: the record read back resolves the same way.
                            let reread = try JSONDecoder().decode(
                                ProcessingAttention.self, from: JSONEncoder().encode(attention)
                            )
                            XCTAssertNotNil(reread.currentFailure, label)
                            XCTAssertEqual(reread.resolvedKind, attention.kind, label)
                            XCTAssertEqual(reread.resolvedPrimaryAction, attention.primaryAction, label)
                        }
                    }
                }
            }
        }
    }

    /// The two records the review found: a rename failure whose text names a missing
    /// file, and a Traditional Chinese permission sentence whose 設定 reads as setup.
    func testSpecificStoredKindsFromTheStatusTextStillWin() throws {
        let saved = CoreL10n.language
        defer { CoreL10n.setLanguage(saved) }
        let cases: [(file: String, language: ResolvedLanguage, local: Bool, kind: ProcessingAttentionKind,
                     action: ProcessingAttentionAction)] = [
            ("download-rename-no-such-file.txt", .en, false, .fileMissing, .locateFile),
            ("download-rename-no-such-file.txt", .zhHans, true, .fileMissing, .locateFile),
            ("permission-denied.txt", .zhHant, true, .capabilityUnavailable, .prepareLocalRecognition),
        ]
        let all = Dictionary(uniqueKeysWithValues: try fixtures().map { ($0.name, $0.text) })
        for c in cases {
            CoreL10n.setLanguage(c.language)
            let wrapped = try XCTUnwrap(YtDlpEngine.classifiedFailure(
                stderr: try XCTUnwrap(all[c.file]), url: Self.urls[0], stage: .download, hasCookies: false,
                denoInstalled: { true }, log: log, recent: RecentFailures()
            ))
            let attention = try XCTUnwrap(ProcessingAttentionClassifier.classify(
                state: .failed, stage: .recovery,
                statusText: CoreL10n.t(L.Queue.failedWithReason, shortReason(wrapped.legacy)),
                loginSite: nil, usesLocalRecognition: c.local, usesCloudRecognition: false,
                occurredAt: Date(timeIntervalSinceReferenceDate: 7), failure: wrapped.failure
            ))
            XCTAssertEqual(attention.kind, c.kind, c.file)
            XCTAssertEqual(attention.resolvedKind, c.kind, c.file)
            XCTAssertEqual(attention.resolvedPrimaryAction, c.action, c.file)
        }
    }

    // MARK: New download (add card)

    func testAddCardFailuresGiveTheSameRepairTypedAndByText() throws {
        let all = try fixtures()
        try inEveryLanguage {
            for (name, stderr) in all {
                for url in Self.urls {
                    for stage in [FailureStage.sniff, .analyze] {
                        for deno in [false, true] {
                            guard let wrapped = YtDlpEngine.classifiedFailure(
                                stderr: stderr, url: url, stage: stage, hasCookies: false,
                                denoInstalled: { deno }, log: log, recent: RecentFailures()
                            ) else { continue }
                            let typed = ViewModel.newDownloadIssue(for: wrapped, urlString: url, title: nil)
                            let text = ViewModel.newDownloadIssue(for: wrapped.legacy, urlString: url, title: nil)
                            let label = "\(name) \(url) \(stage.rawValue) deno \(deno) \(CoreL10n.language)"
                            XCTAssertEqual(typed.failure, wrapped.failure, label)
                            XCTAssertNil(text.failure, label)
                            XCTAssertEqual(typed.kind, text.kind, label)
                            XCTAssertEqual(typed.recovery, text.recovery, label)
                            XCTAssertEqual(typed.reason, text.reason, label)
                            XCTAssertEqual(typed.detail, text.detail, label)
                            for ffmpegMissing in [false, true] {
                                XCTAssertEqual(
                                    DownloadComponentRepair.repair(for: typed, ffmpegMissing: { ffmpegMissing }),
                                    DownloadComponentRepair.repair(for: text, ffmpegMissing: { ffmpegMissing }),
                                    label
                                )
                            }
                            XCTAssertEqual(
                                Failure.kind(state: .failed, attention: nil, linkFailure: typed.kind, failure: typed.failure?.kind),
                                Failure.kind(state: .failed, attention: nil, linkFailure: text.kind),
                                label
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: Failures that do not come from yt-dlp

    func testComponentPreparationFailureIsTheSameTypedAndByText() throws {
        try inEveryLanguage {
            for cause in ["", "curl: (6) Could not resolve host: github.com", "checksum mismatch for /Users/x/a.zip"] {
                let preparation = ComponentPreparationFailed(reason: cause)
                let reason = preparation.queueReason
                let failure = preparation.classified
                XCTAssertEqual(failure.kind, .componentMissing)
                XCTAssertEqual(failure.component, .preparation)
                XCTAssertEqual(failure.stage, .prepareComponents)
                XCTAssertFalse(failure.detail?.contains("/Users/x") ?? false, "the detail is redacted")
                for ffmpegMissing in [false, true] {
                    XCTAssertEqual(
                        DownloadComponentRepair.repair(for: failure, ffmpegMissing: { ffmpegMissing }),
                        textQueueRepair(reason: reason, problem: .preparation, ffmpegMissing: ffmpegMissing),
                        cause
                    )
                }
                XCTAssertEqual(
                    LibraryWorkspaceModel.liveFailureKind(raw: reason, needsLogin: false, failure: failure),
                    LibraryWorkspaceModel.liveFailureKind(raw: reason, needsLogin: false, failure: nil)
                )
            }
        }
    }

    func testDiskShortfallIsTheSameTypedAndByText() throws {
        try inEveryLanguage {
            let message = DownloadSpaceCheck.message(for: .init(required: 3_200_000_000, available: 1_100_000_000))
            let failure = MoongateCore.Failure(kind: .diskFull, stage: .download)
            for ffmpegMissing in [false, true] {
                XCTAssertEqual(
                    DownloadComponentRepair.repair(for: failure, ffmpegMissing: { ffmpegMissing }),
                    textQueueRepair(reason: message, problem: nil, ffmpegMissing: ffmpegMissing)
                )
            }
            XCTAssertEqual(
                LibraryWorkspaceModel.liveFailureKind(raw: message, needsLogin: false, failure: failure),
                LibraryWorkspaceModel.liveFailureKind(raw: message, needsLogin: false, failure: nil)
            )
        }
    }

    func testMissingBinaryIsTheSameTypedAndPlain() {
        for (name, component) in [("yt-dlp", FailureComponent.ytDlp), ("ffmpeg", .ffmpeg)] {
            let plain = MoongateError.binaryNotFound(name)
            let wrapped = ClassifiedError(
                failure: MoongateCore.Failure(kind: .componentMissing, component: component), legacy: plain
            )
            for ffmpegMissing in [false, true] {
                XCTAssertEqual(
                    DownloadComponentRepair.repair(for: wrapped, reason: "", ffmpegMissing: { ffmpegMissing }),
                    DownloadComponentRepair.repair(for: plain, reason: "", ffmpegMissing: { ffmpegMissing }),
                    name
                )
            }
            let typed = ViewModel.newDownloadIssue(for: wrapped, urlString: Self.urls[0], title: nil)
            let text = ViewModel.newDownloadIssue(for: plain, urlString: Self.urls[0], title: nil)
            XCTAssertEqual(typed.kind, text.kind)
            XCTAssertEqual(typed.recovery, text.recovery)
            XCTAssertEqual(typed.reason, text.reason)
        }
    }

    func testMissingReprocessSourceKeepsItsSentence() {
        let error = ViewModel.sourceVideoMissing()
        XCTAssertEqual(error.failure.kind, .fileMissing)
        guard case .analyzeFailed(let reason)? = (error as Error).legacyMoongateError else {
            return XCTFail("the reprocess sheet shows the analyze reason")
        }
        XCTAssertEqual(reason, CoreL10n.t(L.Download.reprocessSourceVideoMissing))
        XCTAssertEqual(error.localizedDescription, MoongateError.analyzeFailed(reason).localizedDescription)
    }

    // MARK: The interface kind

    func testInterfaceKindFromTheTypedFailureMatchesItsProjection() {
        let attentions: [ProcessingAttentionKind?] = [nil] + ProcessingAttentionKind.allCases
        let states: [LibraryItemState?] = [nil] + LibraryItemState.allCases
        for kind in FailureKind.knownCases + [.unrecognized("futureKind")] {
            for attention in attentions {
                for state in states {
                    XCTAssertEqual(
                        Failure.kind(state: state, attention: attention, linkFailure: nil, failure: kind),
                        Failure.kind(state: state, attention: attention, linkFailure: kind.linkFailureKind),
                        "\(kind.rawValue) \(String(describing: attention)) \(String(describing: state))"
                    )
                }
            }
        }
    }

    // MARK: The queue end to end

    func testAFailedItemKeepsItsFailureAndItsFixActionMatchesTheText() async throws {
        let stderr = try XCTUnwrap(try fixtures().first { $0.name == "youtube-nsig-outdated.txt" }).text
        let wrapped = try XCTUnwrap(YtDlpEngine.classifiedFailure(
            stderr: stderr, url: Self.urls[0], stage: .download, hasCookies: false,
            denoInstalled: { true }, log: log, recent: RecentFailures()
        ))
        var repairs: [DownloadComponentRepair?] = []
        for error in [wrapped as Error, wrapped.legacy as Error] {
            let queue = QueueManager(engine: ThrowingEngine(error: error))
            let id = queue.enqueue(
                info: parityVideoInfo(), request: parityRequest(), chineseMode: .off,
                settings: AppSettings(), startImmediately: true
            )
            let item = try await waitForParityFailure(id: id, in: queue)
            XCTAssertEqual(item.failure, error.moongateFailure)
            repairs.append(queue.componentRepair(for: id))
        }
        XCTAssertEqual(repairs, [.update(.outdatedDownloader), .update(.outdatedDownloader)])
    }
}

private actor ThrowingEngine: DownloadEngine {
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

private func parityVideoInfo() -> VideoInfo {
    VideoInfo(
        sourceURL: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        videoID: "parity-video",
        title: "Parity fixture",
        durationText: nil,
        thumbnailURL: nil,
        uploader: nil,
        formats: [FormatChoice(id: "best", label: "Best")],
        subtitles: []
    )
}

private func parityRequest() -> DownloadRequest {
    DownloadRequest(
        url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        videoID: "parity-video",
        formatID: "best",
        subtitleLangs: [],
        autoSubtitleLangs: [],
        destinationDirectory: FileManager.default.temporaryDirectory,
        outputFormat: .original
    )
}

@MainActor
private func waitForParityFailure(id: UUID, in queue: QueueManager) async throws -> QueueManager.QueueItem {
    for _ in 0 ..< 300 {
        if let item = queue.items.first(where: { $0.id == id }), item.stage.isFailed {
            return item
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("Timed out waiting for the item to fail")
    throw CancellationError()
}
