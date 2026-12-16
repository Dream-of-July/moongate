import XCTest
import MoongateMobileCore
@testable import Moongate
@testable import MoongateCore

/// Every consumer reads only the classified `Failure`; the text routing it replaced is kept
/// frozen in `LegacyTextFailureRouting`. For every input the typed path must give the same
/// repair action and the same kind as that text routing did.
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
        LegacyTextFailureRouting.queueRepair(reason: reason, problem: problem, ffmpegMissing: ffmpegMissing)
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
                                    DownloadComponentRepair.repair(for: wrapped, ffmpegMissing: { ffmpegMissing }),
                                    textQueueRepair(reason: reason, problem: nil, ffmpegMissing: ffmpegMissing),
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
                            let textKind = LegacyTextFailureRouting.liveKind(reason: reason, needsLogin: needsLogin)
                            let typedKind = LibraryWorkspaceModel.liveFailureKind(
                                needsLogin: needsLogin, failure: wrapped.failure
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
    /// With the classified failure the sentence is no longer read, so neither becomes
    /// "locate the file" or "set up recognition". The same sentence without a failure
    /// (a status an older version wrote) still reads as it always did.
    func testAClassifiedDownloadFailureIsNotReclassifiedFromItsSentence() throws {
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
            let status = CoreL10n.t(L.Queue.failedWithReason, shortReason(wrapped.legacy))
            XCTAssertNotEqual(wrapped.failure.kind, .fileMissing, c.file)
            XCTAssertNotEqual(wrapped.failure.kind, .recognitionUnavailable, c.file)
            let attention = try XCTUnwrap(ProcessingAttentionClassifier.classify(
                state: .failed, stage: .recovery, statusText: status,
                loginSite: nil, usesLocalRecognition: c.local, usesCloudRecognition: false,
                occurredAt: Date(timeIntervalSinceReferenceDate: 7), failure: wrapped.failure
            ))
            XCTAssertEqual(attention.kind, .processingFailed, c.file)
            XCTAssertEqual(attention.resolvedKind, .processingFailed, c.file)
            XCTAssertEqual(attention.resolvedPrimaryAction, .retry, c.file)

            let legacy = try XCTUnwrap(ProcessingAttentionClassifier.classify(
                state: .failed, stage: .recovery, statusText: status,
                loginSite: nil, usesLocalRecognition: c.local, usesCloudRecognition: false,
                occurredAt: Date(timeIntervalSinceReferenceDate: 7)
            ))
            XCTAssertEqual(legacy.kind, c.kind, c.file)
            XCTAssertEqual(legacy.resolvedKind, c.kind, c.file)
            XCTAssertEqual(legacy.resolvedPrimaryAction, c.action, c.file)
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
                            let label = "\(name) \(url) \(stage.rawValue) deno \(deno) \(CoreL10n.language)"
                            XCTAssertEqual(typed.failure, wrapped.failure, label)
                            let text: LegacyTextFailureRouting.AddCard
                            if let card = LegacyTextFailureRouting.addCard(for: wrapped.legacy) {
                                // Classified: the downloader's text is the detail now, not the sentence.
                                text = card.withDownloaderTextInDetail()
                            } else {
                                // Sign-in: never classified by text, so the plain error gives the reference.
                                let plain = ViewModel.newDownloadIssue(for: wrapped.legacy, urlString: url, title: nil)
                                text = .init(kind: plain.kind, reason: plain.reason, detail: plain.detail, recovery: plain.recovery)
                            }
                            XCTAssertEqual(typed.kind, text.kind, label)
                            XCTAssertEqual(typed.recovery, text.recovery, label)
                            XCTAssertEqual(typed.reason, text.reason, label)
                            XCTAssertEqual(typed.detail, text.detail, label)
                            for ffmpegMissing in [false, true] {
                                XCTAssertEqual(
                                    DownloadComponentRepair.repair(for: typed, ffmpegMissing: { ffmpegMissing }),
                                    LegacyTextFailureRouting.addCardRepair(text, ffmpegMissing: ffmpegMissing),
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
                    LibraryWorkspaceModel.liveFailureKind(needsLogin: false, failure: failure),
                    LegacyTextFailureRouting.liveKind(reason: reason, needsLogin: false)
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
                LibraryWorkspaceModel.liveFailureKind(needsLogin: false, failure: failure),
                LegacyTextFailureRouting.liveKind(reason: message, needsLogin: false)
            )
        }
    }

    /// The engine throws a missing binary classified (see `ytDlpPath`, `ffmpegDirectory`).
    /// The repairs are the ones the plain `binaryNotFound` branch gave: install for yt-dlp,
    /// the Homebrew sheet for ffmpeg, whatever else is missing.
    func testMissingBinaryIsTheSameTypedAndPlain() {
        for (name, component, expected) in [
            ("yt-dlp", FailureComponent.ytDlp, DownloadComponentRepair.install),
            ("ffmpeg", .ffmpeg, .homebrewSheet),
        ] {
            let plain = MoongateError.binaryNotFound(name)
            let wrapped = ClassifiedError(
                failure: MoongateCore.Failure(kind: .componentMissing, component: component), legacy: plain
            )
            let typed = ViewModel.newDownloadIssue(for: wrapped, urlString: Self.urls[0], title: nil)
            for ffmpegMissing in [false, true] {
                XCTAssertEqual(DownloadComponentRepair.repair(for: wrapped, ffmpegMissing: { ffmpegMissing }), expected, name)
                XCTAssertEqual(DownloadComponentRepair.repair(for: typed, ffmpegMissing: { ffmpegMissing }), expected, name)
                XCTAssertEqual(
                    DownloadComponentRepair.repair(for: typed, ffmpegMissing: { ffmpegMissing }),
                    LegacyTextFailureRouting.repair(
                        kind: typed.kind, text: [typed.reason, typed.detail ?? ""].joined(separator: " "),
                        ffmpegMissing: { ffmpegMissing }
                    ),
                    "the add card's repair is the one its text gave: \(name)"
                )
            }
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

    /// The read timeout is the one sentence the engine threw unclassified that the text routing
    /// read as a kind (English "timed out" → network). It is now classified at the throw site.
    /// The sentence is today's; the add card offers the same retry in every language, and in
    /// English it is exactly what the text gave. In Chinese the text found no marker, so the
    /// card now says it is the network, as the English one always did.
    func testAReadTimeoutIsClassifiedAsTheNetworkWithTodaysSentence() {
        let sentences: [ResolvedLanguage: String] = [
            .en: "Reading the video timed out. Check the network and try again.",
            .zhHans: "读取视频超时，请检查网络后重试",
            .zhHant: "讀取影片逾時，請檢查網路後重試",
        ]
        inEveryLanguage {
            let error = YtDlpEngine.readTimedOutError()
            XCTAssertEqual(error.failure.kind, .network)
            guard case .analyzeFailed(let sentence) = error.legacy else { return XCTFail("analyze failure") }
            XCTAssertEqual(sentence, sentences[CoreL10n.language])
            let typed = ViewModel.newDownloadIssue(for: error, urlString: Self.urls[0], title: nil)
            let text = LegacyTextFailureRouting.addCard(for: error.legacy)
            XCTAssertEqual(typed.kind, .network)
            XCTAssertEqual(typed.recovery, .retry)
            XCTAssertEqual(typed.recovery, text?.recovery)
            XCTAssertEqual(typed.reason, CoreL10n.t(L.Download.failureNetwork))
            XCTAssertEqual(typed.detail, sentence)
            if CoreL10n.language == .en {
                XCTAssertEqual(
                    text, .init(kind: typed.kind, reason: typed.reason, detail: typed.detail, recovery: typed.recovery)
                )
            }
        }
    }

    /// The failures that still come without a classification (the app's own sniff sentences,
    /// a read without formats) never read as a kind by their text either, so dropping the
    /// text routing changes nothing for them: no repair, `.other` in the list, and the add
    /// card's sentence, kind and recovery are the ones the text gave.
    func testFailuresLeftUnclassifiedNeverReadAsAKindByTheirText() {
        inEveryLanguage {
            let sniffSentences = [
                "",
                CoreL10n.t(L.Core.pageLoadFailed),
                CoreL10n.t(L.Core.pageMediaFileNotPage, "video/mp4"),
                CoreL10n.t(L.Core.pageTooLarge, 12),
            ]
            let errors = sniffSentences.map(MoongateError.sniffFailed)
                + [MoongateError.analyzeFailed(CoreL10n.t(L.Main.noAvailableFormat))]
            for error in errors {
                let label = "\(error.localizedDescription) \(CoreL10n.language)"
                let reason = error.localizedDescription
                XCTAssertEqual(LinkFailureClassifier.classify(diagnostic: reason), .other, label)
                for ffmpegMissing in [false, true] {
                    XCTAssertNil(textQueueRepair(reason: reason, problem: nil, ffmpegMissing: ffmpegMissing), label)
                    XCTAssertNil(DownloadComponentRepair.repair(for: error, ffmpegMissing: { ffmpegMissing }), label)
                }
                XCTAssertEqual(LibraryWorkspaceModel.liveFailureKind(needsLogin: false, failure: nil), .other)
                let typed = ViewModel.newDownloadIssue(for: error, urlString: Self.urls[2], title: nil)
                XCTAssertEqual(
                    LegacyTextFailureRouting.AddCard(
                        kind: typed.kind, reason: typed.reason, detail: typed.detail, recovery: typed.recovery
                    ),
                    LegacyTextFailureRouting.addCard(for: error),
                    label
                )
            }
        }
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

    /// The fix action comes from the classified failure the item keeps, and is the one its
    /// text gave. The same sentence without a classification offers no component repair:
    /// the failure text is shown, never re-read.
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
        XCTAssertEqual(repairs, [.update(.outdatedDownloader), nil])
        XCTAssertEqual(
            textQueueRepair(reason: shortReason(wrapped.legacy), problem: nil, ffmpegMissing: false),
            .update(.outdatedDownloader)
        )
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

extension LegacyTextFailureRouting.AddCard {
    /// What the frozen text routing's card is once the engine classified the failure. The
    /// routing showed the downloader's own text as the sentence when it found no kind; the
    /// card now says the app's sentence and keeps that text as its detail (tooltip,
    /// diagnostics). Every other card is unchanged: its sentence was already the app's.
    func withDownloaderTextInDetail() -> Self {
        let sentences = [
            L.Download.failureNetwork, L.Download.failureComponentsNeeded, L.Download.failureComponentOutdated,
            L.Download.failureUnsupported, L.Download.failureUnknown,
        ].map { CoreL10n.t($0) }
        guard detail == nil, !sentences.contains(reason) else { return self }
        return .init(
            kind: kind,
            reason: CoreL10n.t(kind == .unsupported ? L.Download.failureUnsupported : L.Download.failureUnknown),
            detail: reason,
            recovery: recovery
        )
    }
}
