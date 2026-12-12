import XCTest
@testable import MoongateCore

/// `ProcessingAttention` carries an optional classified `failure`. The Chinese
/// title and summary are still written as before, records without the key
/// read exactly as they always did, and an older version can read and write
/// records that have it.
final class LibraryFailureAttentionTests: XCTestCase {
    private typealias Object = [String: Any]

    private var directory: URL!
    private var fileURL: URL { directory.appendingPathComponent("library.json") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoongateLibraryFailure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Every sentence the library has stored

    /// (kind, title, summary, action) as earlier versions wrote them (failure map, section D).
    private static let storedSentences: [(String, String, String, String)] = [
        ("loginRequired", "需要登录", "请登录后重试。", "login"),
        ("loginRequired", "需要登录", "请登录 example.com 后重试。", "login"),
        ("loginRequired", "需要登录", "请登录 bilibili.com 后重试。", "login"),
        ("loginRequired", "需要登录", "请登录 m.youtube.com 后重试。", "login"),
        ("fileMissing", "找不到文件", "原文件已移动或不可用。", "locateFile"),
        ("capabilityUnavailable", "需要准备字幕识别", "字幕识别尚未准备好。", "prepareLocalRecognition"),
        ("capabilityUnavailable", "需要准备字幕识别", "本地字幕识别尚未准备好。", "prepareLocalRecognition"),
        ("capabilityUnavailable", "需要准备字幕识别", "云端字幕识别尚未准备好。", "configureCloudRecognition"),
        ("interrupted", "任务已中断", "上次任务已中断。", "restart"),
        ("processingFailed", "处理失败", "处理未完成，可重试。", "retry"),
        ("needsReview", "需要重新检查", "需要重新检查此任务。", "review"),
    ]

    private func attention(_ sentence: (String, String, String, String), failure: Object? = nil) -> Object {
        var object: Object = [
            "kind": sentence.0, "title": sentence.1, "summary": sentence.2, "primaryAction": sentence.3,
            "stage": "recovery", "occurredAt": 782_345_678.5,
        ]
        if let failure { object["failure"] = failure }
        return object
    }

    private func library(schema: Int, attentions: [Object]) -> Object {
        [
            "folders": [Any](),
            "schemaVersion": schema,
            "items": attentions.enumerated().map { index, attention -> Object in
                [
                    "id": UUID().uuidString,
                    "title": "Video \(index)",
                    "createdAt": 782_345_678.123456,
                    "updatedAt": 782_345_679.5,
                    "versions": [[
                        "id": UUID().uuidString,
                        "number": 1,
                        "createdAt": 782_345_678.123456,
                        "processing": [
                            "state": "failed",
                            "stage": "recovery",
                            "progress": 0,
                            "actualModels": Object(),
                            "configuration": ["outputFormat": "original"],
                            "updatedAt": 782_345_679.25,
                            "attention": attention,
                        ] as Object,
                        "artifacts": [Any](),
                    ] as Object],
                ]
            },
        ]
    }

    private func write(_ object: Object) throws {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: fileURL)
    }

    private func read() throws -> Object {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? Object)
    }

    private func items(_ object: Object) -> NSArray {
        (object["items"] as? [Any] ?? []) as NSArray
    }

    private func loadedAttentions() async throws -> [ProcessingAttention] {
        let loaded = try await LibraryStore(directory: directory).load()
        return loaded.items.map { $0.versions[0].processing.attention! }
    }

    func testEveryStoredSentenceReadsAsBeforeAndSurvivesAWriteInV3AndV4() async throws {
        for schema in [3, 4] {
            let original = library(schema: schema, attentions: Self.storedSentences.map { attention($0) })
            try write(original)

            let store = LibraryStore(directory: directory)
            let loaded = try await store.load()
            for (index, item) in loaded.items.enumerated() {
                let sentence = Self.storedSentences[index]
                let attention = try XCTUnwrap(item.versions[0].processing.attention)
                XCTAssertEqual(attention.kind.rawValue, sentence.0, "\(schema) \(sentence.2)")
                XCTAssertEqual(attention.title, sentence.1, "\(schema) \(sentence.2)")
                XCTAssertEqual(attention.summary, sentence.2, "\(schema) \(sentence.2)")
                XCTAssertEqual(attention.primaryAction.rawValue, sentence.3, "\(schema) \(sentence.2)")
                XCTAssertNil(attention.failure)
                XCTAssertEqual(attention.resolvedKind, attention.kind, "without a failure the stored kind is used")
                XCTAssertEqual(attention.resolvedPrimaryAction, attention.primaryAction)
            }
            try await store.save(loaded)
            XCTAssertEqual(items(try read()), items(original), "schema \(schema): nothing but the version may change")
        }
    }

    func testRecordsWithAFailureKeepTodaysSentencesAndReadTheFailureFirst() async throws {
        let failure: Object = [
            "kind": "fileMissing", "stage": "download", "occurredAt": 782_345_678.5,
        ]
        let original = library(schema: 4, attentions: [
            attention(("processingFailed", "处理失败", "处理未完成，可重试。", "retry"), failure: failure),
            attention(("loginRequired", "需要登录", "请登录 bilibili.com 后重试。", "login"), failure: [
                "kind": "loginRequired", "site": "bilibili.com", "loginVariant": "membersOnly",
                "stage": "download", "occurredAt": 782_345_678.5,
            ]),
        ])
        try write(original)

        let attentions = try await loadedAttentions()
        XCTAssertEqual(attentions[0].kind, .processingFailed)
        XCTAssertEqual(attentions[0].title, "处理失败")
        XCTAssertEqual(attentions[0].summary, "处理未完成，可重试。")
        XCTAssertEqual(attentions[0].failure?.kind, .fileMissing)
        XCTAssertEqual(attentions[0].resolvedKind, .fileMissing)
        XCTAssertEqual(attentions[0].resolvedPrimaryAction, .locateFile)
        XCTAssertEqual(attentions[1].resolvedKind, .loginRequired)
        XCTAssertEqual(attentions[1].resolvedPrimaryAction, .login)
        XCTAssertEqual(attentions[1].failure?.loginVariant, .membersOnly)

        let store = LibraryStore(directory: directory)
        try await store.save(try await store.load())
        XCTAssertEqual(items(try read()), items(original))
    }

    func testAnUnknownFailureKindRoundTripsAndFallsBackToTheStoredKind() async throws {
        let failure: Object = [
            "kind": "quotaExceeded", "stage": "uploadToCloud", "component": "futureTool",
            "occurredAt": 782_345_678.5, "newerField": ["nested": true],
        ]
        let original = library(schema: 4, attentions: [
            attention(("processingFailed", "处理失败", "处理未完成，可重试。", "retry"), failure: failure),
        ])
        try write(original)

        let attention = try await loadedAttentions()[0]
        XCTAssertEqual(attention.failure?.kind, .unrecognized("quotaExceeded"))
        XCTAssertEqual(attention.failure?.stage, .unrecognized("uploadToCloud"))
        XCTAssertEqual(attention.resolvedKind, .processingFailed)
        XCTAssertEqual(attention.resolvedPrimaryAction, .retry)

        // Encoding alone writes the unknown values back unchanged.
        let encoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(attention)) as? Object
        )
        let encodedFailure = try XCTUnwrap(encoded["failure"] as? Object)
        XCTAssertEqual(encodedFailure["kind"] as? String, "quotaExceeded")
        XCTAssertEqual(encodedFailure["stage"] as? String, "uploadToCloud")
        XCTAssertEqual(encodedFailure["component"] as? String, "futureTool")

        // Through the library, fields this version does not know survive too.
        let store = LibraryStore(directory: directory)
        var loaded = try await store.load()
        loaded.items[0].title = "Renamed"
        try await store.save(loaded)
        let written = try read()
        let version = try XCTUnwrap(((written["items"] as? [Object])?[0]["versions"] as? [Object])?[0])
        let writtenFailure = try XCTUnwrap(
            ((version["processing"] as? Object)?["attention"] as? Object)?["failure"] as? Object
        )
        XCTAssertEqual(writtenFailure as NSDictionary, failure as NSDictionary)
    }

    func testAFailureValueThisVersionCannotReadIsIgnoredAndKept() async throws {
        let original = library(schema: 4, attentions: [
            attention(("interrupted", "任务已中断", "上次任务已中断。", "restart"))
                .merging(["failure": "not an object"]) { $1 },
        ])
        try write(original)
        let attention = try await loadedAttentions()[0]
        XCTAssertNil(attention.failure)
        XCTAssertEqual(attention.resolvedKind, .interrupted)

        let store = LibraryStore(directory: directory)
        try await store.save(try await store.load())
        XCTAssertEqual(items(try read()), items(original))
    }

    // MARK: An older version

    /// `ProcessingAttention` as it was before the failure key: same keys, plain decoding.
    private struct PreChangeAttention: Codable, Equatable {
        let kind: String
        let title: String
        let summary: String
        let primaryAction: String
        let stage: String
        let occurredAt: Date
    }

    func testAnOlderReaderDecodesARecordWithAFailureAndIgnoresTheKey() throws {
        let current = ProcessingAttention(
            kind: .processingFailed,
            primaryAction: .retry,
            stage: .recovery,
            occurredAt: Date(timeIntervalSinceReferenceDate: 9),
            failure: MoongateCore.Failure(
                kind: .diskFull, stage: .download, detail: "No space left on device",
                occurredAt: Date(timeIntervalSinceReferenceDate: 9)
            )
        )
        let data = try JSONEncoder().encode(current)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        XCTAssertNotNil(object["failure"])

        let older = try JSONDecoder().decode(PreChangeAttention.self, from: data)
        XCTAssertEqual(older, PreChangeAttention(
            kind: "processingFailed", title: "处理失败", summary: "处理未完成，可重试。",
            primaryAction: "retry", stage: "recovery", occurredAt: Date(timeIntervalSinceReferenceDate: 9)
        ))

        // And a record an older version wrote reads in this one with no failure.
        let olderData = try JSONEncoder().encode(older)
        let read = try JSONDecoder().decode(ProcessingAttention.self, from: olderData)
        XCTAssertNil(read.failure)
        XCTAssertEqual(read.kind, .processingFailed)
        XCTAssertEqual(read.summary, "处理未完成，可重试。")
    }

    // MARK: A failure an older version carried over

    /// What an older writer leaves: its merge only visits keys it knows, so when it
    /// replaces the attention (new kind, action and time) the old `failure` stays.
    private func carriedOver(kind: String, action: String, failureKind: String) -> Object {
        [
            "kind": kind, "title": "x", "summary": "x", "primaryAction": action,
            "stage": "recovery", "occurredAt": 782_345_999.0,
            "failure": ["kind": failureKind, "stage": "download", "occurredAt": 782_345_678.5] as Object,
        ]
    }

    func testAFailureAnOlderWriterCarriedOverIsIgnoredAndKept() async throws {
        let original = library(schema: 4, attentions: [
            carriedOver(kind: "fileMissing", action: "locateFile", failureKind: "loginRequired"),
            carriedOver(kind: "processingFailed", action: "retry", failureKind: "fileMissing"),
            carriedOver(kind: "processingFailed", action: "retry", failureKind: "loginRequired"),
        ])
        try write(original)
        let attentions = try await loadedAttentions()
        XCTAssertNotNil(attentions[0].failure, "still read, so it is written back")
        XCTAssertNil(attentions[0].currentFailure)
        XCTAssertEqual(attentions[0].resolvedKind, .fileMissing)
        XCTAssertEqual(attentions[0].resolvedPrimaryAction, .locateFile)
        for attention in attentions[1...] {
            XCTAssertNil(attention.currentFailure)
            XCTAssertEqual(attention.resolvedKind, .processingFailed)
            XCTAssertEqual(attention.resolvedPrimaryAction, .retry)
        }
        let store = LibraryStore(directory: directory)
        try await store.save(try await store.load())
        let written = try read()
        let failures = (written["items"] as? [Object] ?? []).compactMap {
            ((($0["versions"] as? [Object])?[0]["processing"] as? Object)?["attention"] as? Object)?["failure"]
        }
        XCTAssertEqual(failures.count, 3, "the carried-over failures stay on disk")
    }

    func testRelinkDoesNotCompleteAFailedItemOnACarriedOverFileMissingFailure() async throws {
        let missing = try LibraryArtifact(role: .video, relativePath: "old.mp4")
        let found = try LibraryArtifact(role: .video, relativePath: "new.mp4")
        let stale = try JSONDecoder().decode(
            ProcessingAttention.self,
            from: JSONSerialization.data(withJSONObject: carriedOver(
                kind: "processingFailed", action: "retry", failureKind: "fileMissing"
            ))
        )
        XCTAssertEqual(stale.failure?.kind, .fileMissing)
        let version = LibraryVersion(
            number: 1,
            processing: ProcessingSummary(state: .failed, stage: .complete, progress: 1, attention: stale),
            artifacts: [missing]
        )
        let item = MoongateCore.LibraryItem(title: "Video", versions: [version])
        let store = LibraryStore(directory: directory)
        try await store.upsert(item)

        try await store.relinkArtifact(missing, to: found, itemID: item.id, versionID: version.id)
        let stored = try await store.load().items[0].versions[0]
        XCTAssertEqual(stored.artifacts, [found])
        XCTAssertEqual(stored.processing.state, .failed, "a failed item is not silently marked done")
        XCTAssertEqual(stored.processing.attention?.kind, .processingFailed)
    }

    func testASpecificStoredKindWinsOverTheFailure() {
        let pairs: [(ProcessingAttentionKind, ProcessingAttentionAction)] = [
            (.fileMissing, .locateFile),
            (.capabilityUnavailable, .prepareLocalRecognition),
            (.loginRequired, .login),
            (.interrupted, .restart),
        ]
        for (kind, action) in pairs {
            let attention = ProcessingAttention(
                kind: kind, primaryAction: action, stage: .recovery,
                failure: MoongateCore.Failure(kind: .other, stage: .download)
            )
            XCTAssertNotNil(attention.currentFailure)
            XCTAssertEqual(attention.resolvedKind, kind)
            XCTAssertEqual(attention.resolvedPrimaryAction, action)
        }
    }

    // MARK: Writing

    func testTheLibraryNeverStoresTheToolsDetailLine() throws {
        let failure = MoongateCore.Failure(
            kind: .accessDenied, stage: .download, detail: "HTTP Error 403: Forbidden for /videoplayback"
        )
        let attention = ProcessingAttention(kind: .processingFailed, primaryAction: .retry, stage: .recovery, failure: failure)
        XCTAssertNil(attention.failure?.detail)
        XCTAssertEqual(attention.failure?.kind, .accessDenied)
        let text = String(decoding: try JSONEncoder().encode(attention), as: UTF8.self)
        XCTAssertFalse(text.contains("Forbidden"))
        XCTAssertFalse(text.contains("detail"))
    }

    /// A classified failure rides along without changing what is written, with one
    /// exception: on a failed task its sentence is no longer read, so a network failure
    /// is written like any failure whose sentence names neither a file nor a setting.
    func testTheClassifierWritesTheSameSentencesWithOrWithoutAFailure() {
        let failure = MoongateCore.Failure(kind: .network, stage: .download, detail: "timed out")
        let states: [LibraryItemState] = LibraryItemState.allCases
        let statuses: [String?] = [
            nil, "下载失败：网络连接不稳定或被中断。", "找不到文件 a.mp4", "本地识别尚未准备好", "not configured",
        ]
        for state in states {
            for status in statuses {
                for login in [nil, "www.bilibili.com"] as [String?] {
                    for local in [false, true] {
                        let before = ProcessingAttentionClassifier.classify(
                            state: state, stage: .recovery,
                            statusText: state == .failed ? nil : status, loginSite: login,
                            usesLocalRecognition: local, usesCloudRecognition: !local,
                            occurredAt: Date(timeIntervalSinceReferenceDate: 3)
                        )
                        let after = ProcessingAttentionClassifier.classify(
                            state: state, stage: .recovery, statusText: status, loginSite: login,
                            usesLocalRecognition: local, usesCloudRecognition: !local,
                            occurredAt: Date(timeIntervalSinceReferenceDate: 3), failure: failure
                        )
                        let label = "\(state) \(status ?? "-") \(login ?? "-") \(local)"
                        XCTAssertEqual(after?.kind, before?.kind, label)
                        XCTAssertEqual(after?.title, before?.title, label)
                        XCTAssertEqual(after?.summary, before?.summary, label)
                        XCTAssertEqual(after?.primaryAction, before?.primaryAction, label)
                        XCTAssertEqual(after?.stage, before?.stage, label)
                        XCTAssertEqual(after?.occurredAt, before?.occurredAt, label)
                        if state == .failed || state == .needsAttention {
                            // Stored without its detail and stamped with the attention's time.
                            var expected = failure.persisted
                            expected.occurredAt = Date(timeIntervalSinceReferenceDate: 3)
                            XCTAssertEqual(after?.failure, expected, label)
                            XCTAssertEqual(after?.currentFailure, expected, label)
                        } else {
                            XCTAssertNil(after?.failure, label)
                        }
                    }
                }
            }
        }
    }

    // MARK: The cause, not the sentence

    private func classified(
        _ failure: MoongateCore.Failure?, state: LibraryItemState = .failed, status: String?,
        local: Bool = false, cloud: Bool = false
    ) -> ProcessingAttention? {
        ProcessingAttentionClassifier.classify(
            state: state, stage: .recovery, statusText: status, loginSite: nil,
            usesLocalRecognition: local, usesCloudRecognition: cloud,
            occurredAt: Date(timeIntervalSinceReferenceDate: 9), failure: failure
        )
    }

    func testAClassifiedCauseDecidesAMissingFileAndRecognitionSetup() throws {
        // Sentences that name neither a file nor a setting: only the cause can decide.
        let plain = "处理失败，请重试。"
        let missing = try XCTUnwrap(classified(MoongateCore.Failure(kind: .fileMissing), status: plain))
        XCTAssertEqual(missing.kind, .fileMissing)
        XCTAssertEqual(missing.primaryAction, .locateFile)
        XCTAssertEqual(missing.currentFailure?.kind, .fileMissing)

        let cases: [(engine: RecognitionEngineKind?, local: Bool, cloud: Bool, action: ProcessingAttentionAction,
                     summary: String)] = [
            (.local, false, true, .prepareLocalRecognition, "本地字幕识别尚未准备好。"),
            (.cloud, true, false, .configureCloudRecognition, "云端字幕识别尚未准备好。"),
            // No engine on the failure: the task's own choice says which.
            (nil, false, true, .configureCloudRecognition, "云端字幕识别尚未准备好。"),
            (nil, true, false, .prepareLocalRecognition, "本地字幕识别尚未准备好。"),
            (nil, false, false, .prepareLocalRecognition, "本地字幕识别尚未准备好。"),
        ]
        for c in cases {
            let failure = MoongateCore.Failure(kind: .recognitionUnavailable, recognitionEngine: c.engine)
            let attention = try XCTUnwrap(classified(failure, status: plain, local: c.local, cloud: c.cloud))
            let label = "\(c.engine?.rawValue ?? "-") \(c.local) \(c.cloud)"
            XCTAssertEqual(attention.kind, .capabilityUnavailable, label)
            XCTAssertEqual(attention.primaryAction, c.action, label)
            XCTAssertEqual(attention.summary, c.summary, label)
            // After a restart the stored record reads the same.
            let reread = try JSONDecoder().decode(ProcessingAttention.self, from: JSONEncoder().encode(attention))
            XCTAssertEqual(reread.resolvedKind, .capabilityUnavailable, label)
            XCTAssertEqual(reread.resolvedPrimaryAction, c.action, label)
            XCTAssertEqual(reread.currentFailure?.kind, .recognitionUnavailable, label)
        }
    }

    func testAClassifiedCauseIsNotOverriddenByItsSentence() throws {
        let sentences = ["找不到文件 a.mp4", "No such file or directory", "本地识别尚未准备好", "請到設定中檢查", "not configured"]
        for kind in [FailureKind.network, .diskFull, .folderNotWritable, .componentMissing, .accessDenied, .other] {
            for sentence in sentences {
                for local in [false, true] {
                    let attention = try XCTUnwrap(classified(
                        MoongateCore.Failure(kind: kind), status: sentence, local: local, cloud: !local
                    ))
                    let label = "\(kind.rawValue) \(sentence) \(local)"
                    XCTAssertEqual(attention.kind, .processingFailed, label)
                    XCTAssertEqual(attention.primaryAction, .retry, label)
                    XCTAssertEqual(attention.resolvedPrimaryAction, .retry, label)
                }
            }
        }
    }

    /// A status with no classified cause: one an older version wrote, a subtitle step
    /// that failed, or a partial result. Their sentences must keep matching.
    func testAStatusWithoutACauseIsStillReadFromItsSentence() throws {
        let missingFile = [
            "文件已移动", "文件已移動", "文件缺失", "文件不存在", "找不到文件",
            "失败：找不到文件 a.mp4", "File not found", "missing file", "file moved", "No such file or directory",
        ]
        let needsSetup = [
            "所选的本地转录模型尚未准备好。", "本機辨識尚未準備好", "识别未准备", "辨識未準備", "云端识别未配置",
            "雲端辨識未設定", "需要设置", "需要設定", "Cloud recognition needs setup.", "Setup required",
            "not ready", "not configured", "Configure cloud recognition before retrying.",
        ]
        // A cause this version does not know (written by a newer one) says nothing either.
        let causes: [MoongateCore.Failure?] = [nil, MoongateCore.Failure(kind: .unrecognized("fromANewerVersion"))]
        for state in [LibraryItemState.failed, .partialSuccess] {
            for cause in causes {
                for sentence in missingFile {
                    let attention = try XCTUnwrap(classified(cause, state: state, status: sentence, local: true))
                    XCTAssertEqual(attention.kind, .fileMissing, "\(state) \(sentence)")
                    XCTAssertEqual(attention.primaryAction, .locateFile, "\(state) \(sentence)")
                }
                for sentence in needsSetup {
                    let local = try XCTUnwrap(classified(cause, state: state, status: sentence, local: true))
                    XCTAssertEqual(local.kind, .capabilityUnavailable, "\(state) \(sentence)")
                    XCTAssertEqual(local.primaryAction, .prepareLocalRecognition, "\(state) \(sentence)")
                    let cloud = try XCTUnwrap(classified(cause, state: state, status: sentence, cloud: true))
                    XCTAssertEqual(cloud.kind, .capabilityUnavailable, "\(state) \(sentence)")
                    XCTAssertEqual(cloud.primaryAction, .configureCloudRecognition, "\(state) \(sentence)")
                    // Recognition was not part of the task: nothing to set up.
                    let neither = try XCTUnwrap(classified(cause, state: state, status: sentence))
                    XCTAssertEqual(neither.kind, .processingFailed, "\(state) \(sentence)")
                }
            }
        }
        // A partial result never carries a cause, so its sentence is read even next to one.
        let partial = try XCTUnwrap(classified(
            MoongateCore.Failure(kind: .network), state: .partialSuccess, status: "找不到文件", local: true
        ))
        XCTAssertEqual(partial.kind, .fileMissing)
        XCTAssertNil(partial.failure)
    }

    // MARK: Checked facts, for a status this version wrote

    private func checked(
        _ facts: ProcessingStopFacts, state: LibraryItemState, status: String?,
        failure: MoongateCore.Failure? = nil, local: Bool = true, cloud: Bool = true
    ) -> ProcessingAttention? {
        ProcessingAttentionClassifier.classify(
            state: state, stage: .recovery, statusText: status, loginSite: nil,
            usesLocalRecognition: local, usesCloudRecognition: cloud,
            occurredAt: Date(timeIntervalSinceReferenceDate: 11), failure: failure, facts: facts
        )
    }

    /// With checked facts the sentence is never read: whatever it says about files or
    /// settings, a task with nothing missing and recognition able to run just failed.
    func testCheckedFactsMakeTheSentenceIrrelevant() throws {
        let sentences = [
            "找不到文件 a.mp4", "文件已移动", "No such file or directory", "本地识别尚未准备好", "云端识别未配置",
            "尚未配置 API 凭证，请在设置里填写。", "請到設定中檢查", "not configured", "Setup required", nil,
        ]
        for state in [LibraryItemState.failed, .partialSuccess] {
            for sentence in sentences {
                let label = "\(state) \(sentence ?? "-")"
                let plain = try XCTUnwrap(checked(ProcessingStopFacts(), state: state, status: sentence))
                XCTAssertEqual(plain.kind, .processingFailed, label)
                XCTAssertEqual(plain.primaryAction, .retry, label)
                XCTAssertNil(plain.failure, label)

                let missing = try XCTUnwrap(checked(ProcessingStopFacts(videoIsMissing: true), state: state, status: sentence))
                XCTAssertEqual(missing.kind, .fileMissing, label)
                XCTAssertEqual(missing.primaryAction, .locateFile, label)
                XCTAssertEqual(missing.currentFailure?.kind, .fileMissing, label)

                let engines: [(RecognitionEngineKind, ProcessingAttentionAction, String)] = [
                    (.local, .prepareLocalRecognition, "本地字幕识别尚未准备好。"),
                    (.cloud, .configureCloudRecognition, "云端字幕识别尚未准备好。"),
                ]
                for (engine, action, summary) in engines {
                    let setup = try XCTUnwrap(checked(
                        ProcessingStopFacts(unavailableRecognition: engine), state: state, status: sentence
                    ))
                    XCTAssertEqual(setup.kind, .capabilityUnavailable, label)
                    XCTAssertEqual(setup.primaryAction, action, label)
                    XCTAssertEqual(setup.summary, summary, label)
                    XCTAssertEqual(setup.currentFailure?.kind, .recognitionUnavailable, label)
                    XCTAssertEqual(setup.currentFailure?.recognitionEngine, engine, label)
                    // After a restart the stored record reads the same.
                    let reread = try JSONDecoder().decode(ProcessingAttention.self, from: JSONEncoder().encode(setup))
                    XCTAssertEqual(reread.resolvedKind, .capabilityUnavailable, label)
                    XCTAssertEqual(reread.resolvedPrimaryAction, action, label)
                }
            }
        }
    }

    func testACauseFromTheFailingCodeComesBeforeCheckedFacts() throws {
        let network = MoongateCore.Failure(kind: .network, stage: .download)
        let attention = try XCTUnwrap(checked(
            ProcessingStopFacts(videoIsMissing: true, unavailableRecognition: .local),
            state: .failed, status: "找不到文件", failure: network
        ))
        XCTAssertEqual(attention.kind, .processingFailed)
        XCTAssertEqual(attention.currentFailure?.kind, .network)
        // Facts say nothing about a state that is not a stopped task.
        XCTAssertNil(checked(ProcessingStopFacts(videoIsMissing: true), state: .completed, status: "找不到文件"))
        XCTAssertNil(checked(ProcessingStopFacts(videoIsMissing: true), state: .queued, status: "找不到文件"))
        // A missing video comes before recognition that cannot run.
        XCTAssertEqual(
            ProcessingStopFacts(videoIsMissing: true, unavailableRecognition: .cloud).cause?.kind, .fileMissing
        )
        XCTAssertNil(ProcessingStopFacts().cause)
    }

    /// Records an older version stored: the kind it chose from the sentence, no failure.
    func testRecordsStoredByOlderVersionsKeepTheirKindAndAction() throws {
        let stored: [(kind: String, title: String, summary: String, action: String,
                      expectedKind: ProcessingAttentionKind, expectedAction: ProcessingAttentionAction)] = [
            ("fileMissing", "找不到文件", "原文件已移动或不可用。", "locateFile", .fileMissing, .locateFile),
            ("capabilityUnavailable", "需要准备字幕识别", "本地字幕识别尚未准备好。", "prepareLocalRecognition",
             .capabilityUnavailable, .prepareLocalRecognition),
            ("capabilityUnavailable", "需要准备字幕识别", "云端字幕识别尚未准备好。", "configureCloudRecognition",
             .capabilityUnavailable, .configureCloudRecognition),
        ]
        for record in stored {
            let json = """
            {"kind":"\(record.kind)","title":"\(record.title)","summary":"\(record.summary)",\
            "primaryAction":"\(record.action)","stage":"recovery","occurredAt":5}
            """
            let attention = try JSONDecoder().decode(ProcessingAttention.self, from: Data(json.utf8))
            XCTAssertNil(attention.failure, record.summary)
            XCTAssertEqual(attention.resolvedKind, record.expectedKind, record.summary)
            XCTAssertEqual(attention.resolvedPrimaryAction, record.expectedAction, record.summary)
            XCTAssertEqual(attention.title, record.title, record.summary)
            XCTAssertEqual(attention.summary, record.summary, record.summary)
            // Written back as it was read.
            let rewritten = try JSONDecoder().decode(ProcessingAttention.self, from: JSONEncoder().encode(attention))
            XCTAssertEqual(rewritten, attention, record.summary)
        }
    }

    func testTheResolvedActionFollowsTheResolvedKind() {
        func resolved(_ kind: FailureKind, engine: RecognitionEngineKind? = nil) -> ProcessingAttentionAction {
            ProcessingAttention(
                kind: .processingFailed, primaryAction: .retry, stage: .recovery,
                failure: MoongateCore.Failure(kind: kind, recognitionEngine: engine)
            ).resolvedPrimaryAction
        }
        XCTAssertEqual(resolved(.loginRequired), .login)
        XCTAssertEqual(resolved(.fileMissing), .locateFile)
        XCTAssertEqual(resolved(.recognitionUnavailable, engine: .local), .prepareLocalRecognition)
        XCTAssertEqual(resolved(.recognitionUnavailable, engine: .cloud), .configureCloudRecognition)
        XCTAssertEqual(resolved(.interrupted), .restart)
        for kind in [FailureKind.network, .diskFull, .componentMissing, .componentOutdated, .other] {
            XCTAssertEqual(resolved(kind), .retry, kind.rawValue)
        }
        // Same category: the stored action stays, whatever it is.
        let stored = ProcessingAttention(
            kind: .processingFailed, primaryAction: .review, stage: .recovery,
            failure: MoongateCore.Failure(kind: .network)
        )
        XCTAssertEqual(stored.resolvedPrimaryAction, .review)
    }
}
