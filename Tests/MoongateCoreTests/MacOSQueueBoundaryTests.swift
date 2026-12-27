import XCTest

final class MacOSQueueBoundaryTests: XCTestCase {
    func testQueueItemKeepsStableLibraryItemAndVersionIdentity() throws {
        let source = try queueManagerSource()

        XCTAssertTrue(source.contains("let libraryItemID: UUID"))
        XCTAssertTrue(source.contains("let libraryVersionID: UUID"))
        XCTAssertTrue(source.contains("libraryItemID: libraryItemID ?? id"))
        XCTAssertTrue(source.contains("libraryVersionID: libraryVersionID ?? UUID()"))
        XCTAssertTrue(source.contains("func enqueueReprocess("))
    }

    func testStartedDraftIsNotExposedAsEditableQueuedWork() throws {
        let source = try queueManagerSource()
        let workspace = try workspaceModelSource()

        XCTAssertTrue(source.contains("var isDeferredDraft: Bool"))
        XCTAssertTrue(source.contains("stage == .queued && task == nil"))
        XCTAssertTrue(workspace.contains("guard let queueItem = queueItem(for: itemID), queueItem.isDeferredDraft else"),
                      "只有尚未开始的任务才能开始或改选项")
    }

    func testIsolatedFormatReprocessTranscodesWithoutInvokingDownloadEngine() throws {
        let source = try queueManagerSource()
        let pipeline = try XCTUnwrap(functionBody(named: "runPipeline", in: source))
        let helper = try XCTUnwrap(functionBody(named: "transcodeExistingVideoIfNeeded", in: source))

        XCTAssertTrue(pipeline.contains("if context.skipDownload"))
        XCTAssertTrue(pipeline.contains("transcodeExistingVideoIfNeeded("),
                      "有 vN 副本时应复用统一转码路径")
        XCTAssertTrue(source.contains("await self.runPipeline(context)"),
                      "重新处理必须由明确的 reuse 标记决定是否下载")
        XCTAssertTrue(helper.contains("Transcoder().transcode("))
        XCTAssertFalse(helper.contains("engine.download("),
                       "本地格式重新处理不能偷偷重新下载源视频")
        XCTAssertTrue(source.contains("libraryVersionID: UUID"),
                      "队列版本身份必须由调用方透传，而不是在执行期临时生成")
    }

    func testQueueRunContextUsesOneImmutableProcessingSnapshot() throws {
        let source = try queueManagerSource()
        let beginRun = try XCTUnwrap(functionBody(named: "beginRun", in: source))

        XCTAssertTrue(source.contains("let snapshot: ProcessingSnapshot"),
                      "运行上下文必须保存单一不可变处理快照，而不是分别读可变 QueueItem 字段")
        XCTAssertTrue(beginRun.contains("let snapshot = ProcessingSnapshot("),
                      "只有开始任务时才能冻结请求、模式、设置与既有产物")
        XCTAssertTrue(beginRun.contains("snapshot: snapshot"),
                      "运行上下文必须接收同一个已冻结快照")
        XCTAssertTrue(beginRun.contains("let asr = makeASRRunResources(settings: snapshot.settings)"),
                      "开始任务时还必须冻结 ASR 资源，不能在流水线中回读当前设置")
        XCTAssertTrue(source.contains("var request: DownloadRequest { snapshot.request }"))
        XCTAssertTrue(source.contains("var initialFiles: [URL] { snapshot.initialFiles }"))
    }

    func testCompletedQueueItemCanRetryWithLocalASRWithoutRedownloading() throws {
        let queueManager = try queueManagerSource()

        let retryBody = try XCTUnwrap(functionBody(named: "retryWithLocalASR", in: queueManager))
        let helperBody = try XCTUnwrap(functionBody(named: "localASRRetryRequest", in: queueManager))

        XCTAssertTrue(retryBody.contains("localASRRetryRequest(for: old.request)"))
        XCTAssertTrue(retryBody.contains("localASRGenerator != nil"))
        XCTAssertFalse(retryBody.contains("old.chineseMode != .off"))
        XCTAssertTrue(retryBody.contains("let retryMode: ChineseSubtitleMode = .burnIn"))
        XCTAssertTrue(retryBody.contains("hasVideo"))
        XCTAssertTrue(retryBody.contains("$0.request = request"))
        XCTAssertTrue(retryBody.contains("$0.chineseMode = retryMode"))
        XCTAssertTrue(retryBody.contains("$0.progressPlan = Self.progressPlan(for: request, mode: retryMode)"))
        XCTAssertTrue(retryBody.contains("$0.workPlan = Self.workPlan(for: request, mode: retryMode)"))
        XCTAssertTrue(retryBody.contains("_ = beginRun(id: id)"))
        XCTAssertTrue(helperBody.contains("SubtitleLanguageRecommender.inferredLocalASRLanguageCode(title: $0)"))
        XCTAssertTrue(helperBody.contains("languageCode.isEmpty ? (inferredLanguageCode ?? \"auto\") : languageCode"))
        XCTAssertTrue(helperBody.contains("source?.label ?? CoreL10n.t(L.Ready.localASRAutoDetectLabel)"))
        XCTAssertTrue(helperBody.contains("sourceKind: .localASR"))
        XCTAssertTrue(helperBody.contains("provider: \"whisper.cpp\""))
        XCTAssertTrue(helperBody.contains("variant: \"local\""))
        XCTAssertTrue(queueManager.contains("existingLocalASRSubtitleIsUsable(existing, languageCode: languageCode, request: request)"))
        XCTAssertTrue(queueManager.contains("LocalASRConfidence.assessSubtitle"))
        XCTAssertTrue(queueManager.contains("CoreL10n.t(L.Queue.localASRGeneratedSubtitleReady)"))
        XCTAssertTrue(queueManager.contains("func canRetryWithLocalASR(_ id: UUID) -> Bool"))
        XCTAssertFalse(try XCTUnwrap(functionBody(named: "canRetryWithLocalASR", in: queueManager)).contains("localASRGenerator != nil"))
        XCTAssertTrue(queueManager.contains("var hasLocalASRGenerator: Bool"))
    }

    func testPauseDoesNotReleaseTranslationSlot() throws {
        let source = try queueManagerSource()
        let pauseBody = try XCTUnwrap(functionBody(named: "pause", in: source))

        XCTAssertTrue(pauseBody.contains("holding.pool !== translatePool"))
        XCTAssertLessThan(
            try XCTUnwrap(pauseBody.range(of: "holding.pool !== translatePool")).lowerBound,
            try XCTUnwrap(pauseBody.range(of: "holding.pool.release()")).lowerBound
        )
        XCTAssertTrue(pauseBody.contains("翻译请求不是本地可挂起进程"))
    }

    func testPauseResumeReportSuccessAndConfirmPauseBeforeReleasingSlot() throws {
        let source = try queueManagerSource()
        let pauseBody = try XCTUnwrap(functionBody(named: "pause", in: source))
        let resumeBody = try XCTUnwrap(functionBody(named: "resume", in: source))

        XCTAssertTrue(source.contains("@discardableResult\n    public func pause(_ id: UUID) -> Bool"))
        XCTAssertTrue(source.contains("@discardableResult\n    public func resume(_ id: UUID) -> Bool"))
        XCTAssertTrue(pauseBody.contains("guard target.control.pause() else { return false }"))
        XCTAssertLessThan(
            try XCTUnwrap(pauseBody.range(of: "target.control.pause()")).lowerBound,
            try XCTUnwrap(pauseBody.range(of: "holding.pool.release()")).lowerBound
        )
        XCTAssertTrue(pauseBody.contains("return true"))
        XCTAssertTrue(resumeBody.contains("guard target.control.resume() else { return false }"))
        XCTAssertTrue(directResumePublishesFreshState(in: resumeBody),
                      "Direct Resume must confirm its token, clear Pause and stale slot-wait in one update, then report success")
        XCTAssertTrue(resumeBody.contains("return true"))
    }

    func testDirectResumeBoundaryRejectsWrongOrNonAtomicStateWrites() {
        let direct = """
        guard let parked = resumePool.removeValue(forKey: id),
              parked.generation == target.generation else {
            // No held slot to acquire.
            guard target.control.resume() else { return false }
            update ( id ) { $0.isPaused=false; $0.resumeSlotWaitGeneration = nil }
            resumeConversionLane(id, generation: target.generation)
            return true
        }
        """
        XCTAssertTrue(directResumePublishesFreshState(in: direct))
        for (expected, incorrect) in [
            ("$0.isPaused=false", "$0.isPaused=true"),
            ("$0.resumeSlotWaitGeneration = nil", "$0.stageSlotWait = nil"),
            ("$0.resumeSlotWaitGeneration = nil", ""),
            ("$0.resumeSlotWaitGeneration = nil", "$0.resumeSlotWaitGeneration = generation"),
            ("; $0.resumeSlotWaitGeneration", " }; update(id) { $0.resumeSlotWaitGeneration"),
            ("guard target.control.resume()", "guard target.control.pause()"),
            ("else { return false }", "else { return true }"),
            ("return true", "return false")
        ] {
            XCTAssertTrue(direct.contains(expected))
            XCTAssertFalse(directResumePublishesFreshState(in: direct.replacingOccurrences(of: expected, with: incorrect)),
                           "Accepted incorrect direct Resume: \(incorrect)")
        }
        let wrongBranch = direct.replacingOccurrences(
            of: "parked.generation == target.generation else", with: "parked.generation == target.generation, enabled else"
        )
        XCTAssertFalse(directResumePublishesFreshState(in: wrongBranch))
    }

    func testPostDownloadTranscodingUsesTypedProgressState() throws {
        let source = try queueManagerSource()

        XCTAssertTrue(source.contains("enum PostDownloadProcessingKind"))
        XCTAssertTrue(source.contains("postDownloadProcessingKind"))
        XCTAssertTrue(source.contains("postDownloadProcessingKind = .generic"))
        XCTAssertTrue(source.contains("postDownloadProcessingKind = .transcoding"))
        XCTAssertTrue(source.contains("postDownloadProcessingKind = nil"))
    }

    func testTranslatedSubtitleSourceFilterUsesAllTargetLanguageSuffixes() throws {
        let source = try queueManagerSource()
        let pickerBody = try XCTUnwrap(functionBody(named: "pickSourceSubtitle", in: source))

        XCTAssertTrue(pickerBody.contains("TranslationLanguage.isTranslatedSubtitleFileName"))
        XCTAssertTrue(pickerBody.contains("\"vtt\""))
        XCTAssertFalse(pickerBody.contains("hasSuffix(\".zh.srt\")"))
    }

    func testLocalASRSourceSRTIsGeneratedBeforeSourceSubtitlePicking() throws {
        let source = try queueManagerSource()
        let pipelineBody = try XCTUnwrap(functionBody(named: "runPipeline", in: source))
        let pickerRankBody = try XCTUnwrap(functionBody(named: "subtitleSourceRank", in: source))

        XCTAssertTrue(source.contains("localASRGenerator"))
        XCTAssertTrue(source.contains("generateSourceSubtitle"))
        XCTAssertTrue(source.contains("applyASRProgress"))
        XCTAssertTrue(pipelineBody.contains("prepareLocalASRSourceSubtitleIfNeeded"))
        XCTAssertLessThan(
            try XCTUnwrap(pipelineBody.range(of: "prepareLocalASRSourceSubtitleIfNeeded")).lowerBound,
            try XCTUnwrap(pipelineBody.range(of: "pickSourceSubtitle")).lowerBound
        )
        XCTAssertTrue(pickerRankBody.contains("isLocalASRSubtitle"))
    }

    func testLocalASRSourceSRTCanBeSavedWithoutTranslationOrBurning() throws {
        let source = try queueManagerSource()
        let pipelineBody = try XCTUnwrap(functionBody(named: "runPipeline", in: source))

        XCTAssertTrue(pipelineBody.contains("let shouldResolveSourceOnly = mode == .off"))
        XCTAssertTrue(pipelineBody.contains("request.primarySubtitleTrack != nil"))
        XCTAssertTrue(pipelineBody.contains("request.importedSubtitleFileURL != nil"))
        XCTAssertTrue(pipelineBody.contains("guard mode != .off || shouldResolveSourceOnly else"))
        XCTAssertTrue(pipelineBody.contains("if shouldResolveSourceOnly"))
        XCTAssertLessThan(
            try XCTUnwrap(pipelineBody.range(of: "prepareLocalASRSourceSubtitleIfNeeded")).lowerBound,
            try XCTUnwrap(pipelineBody.range(of: "let shouldResolveSourceOnly = mode == .off")).lowerBound
        )
    }

    func testFreshReprocessRetainsStagedSubtitleArtifacts() throws {
        let source = try queueManagerSource()
        let pipelineBody = try XCTUnwrap(functionBody(named: "runPipeline", in: source))

        XCTAssertTrue(pipelineBody.contains("retainedSubtitleFiles"),
                      "重新获取画质不能以下载结果覆盖已隔离的字幕 sidecar")
        XCTAssertTrue(pipelineBody.contains("context.initialFiles.filter"))
        XCTAssertTrue(pipelineBody.contains("downloadFiles.append(subtitle)"))
    }

    func testQueueUsesPrimarySubtitleTrackForSourcePickingAndTranslationContext() throws {
        let source = try queueManagerSource()
        let pipelineBody = try XCTUnwrap(functionBody(named: "runPipeline", in: source))
        let pickerBody = try XCTUnwrap(functionBody(named: "pickSourceSubtitle", in: source))

        XCTAssertTrue(pipelineBody.contains("request.primarySubtitleTrack"))
        XCTAssertTrue(pipelineBody.contains("preferredTrack: primarySubtitleTrack"))
        XCTAssertTrue(pipelineBody.contains("sourceLanguage: primarySubtitleTrack?.languageCode"))
        XCTAssertFalse(pipelineBody.contains("sourceLanguage: preferredLang"))
        XCTAssertTrue(source.contains("preferredTrack: SubtitleChoice?"))
        XCTAssertTrue(pickerBody.contains("preferredTrack?.sourceKind == .localASR"))
        XCTAssertTrue(pickerBody.contains("preferredTrack.sourceKind != .localASR"))
    }

    func testLocalASRRetryReusesExistingGeneratedSourceSRTBeforeInvokingRecognizerAgain() throws {
        let source = try queueManagerSource()
        let helperBody = try XCTUnwrap(functionBody(named: "existingLocalASRSubtitle", in: source))
        let prepareBody = try XCTUnwrap(functionBody(named: "prepareLocalASRSourceSubtitleIfNeeded", in: source))

        XCTAssertTrue(helperBody.contains("isLocalASRSubtitle"))
        XCTAssertTrue(helperBody.contains("langCode(ofSubtitle:"))
        // BUG-C 回归：auto/空 语言码必须通配命中任意 .local-asr.*.srt（产物名用检测到的语言，不是 auto），
        // 否则完成项以 auto 重跑会重复抽音频 / 重跑 whisper。
        XCTAssertTrue(helperBody.contains("wildcard"))
        XCTAssertTrue(helperBody.contains("\"auto\""))
        XCTAssertTrue(prepareBody.contains("if let existing = Self.existingLocalASRSubtitle"))
        XCTAssertLessThan(
            try XCTUnwrap(prepareBody.range(of: "if let existing = Self.existingLocalASRSubtitle")).lowerBound,
            try XCTUnwrap(prepareBody.range(of: "generateSourceSubtitle")).lowerBound
        )
    }

    func testQueueStopsDirectLocalASRFlowWhenRecognizerProducesNearEmptyTranscript() throws {
        let source = try queueManagerSource()
        let prepareBody = try XCTUnwrap(functionBody(named: "prepareLocalASRSourceSubtitleIfNeeded", in: source))

        XCTAssertTrue(prepareBody.contains("nearEmptyTranscript"))
        XCTAssertTrue(prepareBody.contains("throw MoongateError.downloadFailed"))
        XCTAssertLessThan(
            try XCTUnwrap(prepareBody.range(of: "nearEmptyTranscript")).lowerBound,
            try XCTUnwrap(prepareBody.range(of: "if !nextFiles.contains(sourceSRT)")).lowerBound
        )
    }

    func testNormalSubtitlePathDoesNotRunLocalASRWork() throws {
        let source = try queueManagerSource()
        let workPlanBody = try XCTUnwrap(functionBody(named: "workPlan", in: source))
        let languageBody = try XCTUnwrap(functionBody(named: "localASRLanguageCode", in: source))
        let prepareBody = try XCTUnwrap(functionBody(named: "prepareLocalASRSourceSubtitleIfNeeded", in: source))

        XCTAssertTrue(workPlanBody.contains("let needsLocalASR = shouldPrepareLocalASRSource(for: request)"))
        XCTAssertTrue(workPlanBody.contains("shouldExtractAudio: needsLocalASR"))
        XCTAssertTrue(workPlanBody.contains("shouldRunASR: needsLocalASR"))
        XCTAssertTrue(workPlanBody.contains("shouldSegmentSubtitles: needsLocalASR"))
        XCTAssertTrue(languageBody.contains("if let primarySubtitleTrack = request.primarySubtitleTrack"))
        XCTAssertTrue(languageBody.contains("primarySubtitleTrack.sourceKind == .localASR ? primarySubtitleTrack.languageCode : nil"))
        XCTAssertTrue(languageBody.contains("guard shouldPrepareLocalASRSource(for: request) else { return nil }"))
        XCTAssertTrue(source.contains("let hasNonLocalTrack = request.requestedSubtitleTracks.contains { $0.sourceKind != .localASR }"))
        XCTAssertTrue(prepareBody.contains("guard let languageCode = Self.localASRLanguageCode(in: request) else"))
        XCTAssertTrue(prepareBody.contains("return files"))
        XCTAssertLessThan(
            try XCTUnwrap(prepareBody.range(of: "guard let languageCode = Self.localASRLanguageCode")).lowerBound,
            try XCTUnwrap(prepareBody.range(of: "generateSourceSubtitle")).lowerBound
        )
    }

    func testQueueCompletionNotificationsAreCoalescedAtAllDoneBoundary() throws {
        let source = try queueManagerSource()

        XCTAssertTrue(source.contains("QueueCompletionNotification"))
        XCTAssertTrue(source.contains("completionNotifier"))
        XCTAssertTrue(source.contains("notifiedTerminalIDs"))
        XCTAssertTrue(source.contains("notifyQueueCompletionIfNeeded()"))
        XCTAssertTrue(source.contains("guard openItems.isEmpty else { return }"))
    }

    /// M3：下载后源质量解析的接线必须存在于 QueueManager——平台自动字幕过质量门，
    /// 不可用且本地识别可用时自动回退 whisper（不比时序），并把来源/原因记到 item 上供 UI 展开区显示。
    func testQueueManagerWiresPostDownloadQualityGateFallback() throws {
        let source = try queueManagerSource()
        XCTAssertTrue(source.contains("resolveSubtitleSourceWithQualityGate"))
        XCTAssertTrue(source.contains("appendImportedSubtitleFileIfNeeded"))
        XCTAssertTrue(source.contains("request.importedSubtitleFileURL"))
        XCTAssertTrue(source.contains("preferredTrack.metadata[\"path\"]"))
        XCTAssertTrue(source.contains("isImportedSubtitle"))
        XCTAssertTrue(source.contains("SubtitleSourceResolver.resolve"))
        XCTAssertTrue(source.contains("request.subtitleSourcePolicy"))
        XCTAssertTrue(source.contains("request.subtitleSourcePolicy == .compareLocalASR"))
        XCTAssertTrue(source.contains("request.subtitleSourcePolicy == .cloudASR"))
        // 是否生成 Whisper 的决策统一走 SubtitleSourceDecisionEngine（门每候选只跑一次、按 policy 出计划），
        // 不再用"门(布尔) || 评分器(枚举)"双裁决 OR，也不再在 QueueManager 内单独跑门。
        XCTAssertTrue(source.contains("SubtitleSourceDecisionEngine.assess"))
        XCTAssertTrue(source.contains("SubtitleSourceDecisionEngine.generationPlan"))
        XCTAssertTrue(source.contains("case .generateLocalASRThenChoose:"))
        XCTAssertTrue(source.contains("case .keepPlatformRecordReasons(let reasons):"))
        XCTAssertTrue(source.contains("case .none:"))
        XCTAssertTrue(source.contains("cloudASRGenerator"))
        XCTAssertTrue(source.contains("CloudASRGeneratorFactory.make("))
        XCTAssertTrue(source.contains("localASRGenerator: localASRGenerator"))
        XCTAssertTrue(source.contains("syncCloudASRGenerator(from settings: AppSettings)"))
        XCTAssertTrue(source.contains("generateCloudASRSourceSubtitle"))
        XCTAssertTrue(source.contains("kind: .cloudASR"))
        XCTAssertTrue(source.contains("provider: \"OpenAI-compatible\""))
        XCTAssertTrue(source.contains("return primarySubtitleTrack.sourceKind == .platformAuto"))
        XCTAssertTrue(source.contains("platformAssessment.gateReasons"))
        // B3 弱语言云端救场(opt-in):autoBest 下本地低质 + 已配置云端 → 改用云端;不自动上传。
        XCTAssertTrue(source.contains("SubtitleSourceDecisionEngine.shouldEscalateGeneratedLocalASR"))
        XCTAssertTrue(source.contains("localASRConfidenceIsLowQuality: generated.confidence?.isLowQuality == true"))
        XCTAssertTrue(source.contains("cloudASRGenerator != nil"))
        XCTAssertTrue(source.contains("usedCloudEscalation"))
        // 防回归：旧的双裁决 OR 与 QueueManager 内单独跑门必须彻底消失。
        XCTAssertFalse(source.contains("platformScore.verdict <= .lowConfidence"))
        XCTAssertFalse(source.contains("shouldGenerateLocalASR"))
        XCTAssertFalse(source.contains("assessPlatformSubtitle"))
        XCTAssertTrue(source.contains("effectivePreferredLanguageCode"))
        XCTAssertTrue(source.contains("$0.resolvedSubtitleSource = resolution.resolved"))
        XCTAssertTrue(source.contains("subtitleSourceNote"))
        XCTAssertTrue(source.contains("pickedIsAuto"))
        XCTAssertTrue(source.contains("primarySubtitleTrack.sourceKind == .platformAuto"))
        XCTAssertFalse(source.contains("pickedSource.pathExtension.lowercased() == \"vtt\"\n            || primarySubtitleTrack?.sourceKind == .platformAuto"))
        XCTAssertTrue(source.contains("subtitleSourceLowQualityEnableLocalASR"))
        XCTAssertTrue(source.contains("subtitleSourceCompareLocalASRUnavailable"))
    }

    private func directResumePublishesFreshState(in resumeBody: String) -> Bool {
        // Match the no-reservation branch, not a similar write on the
        // delayed acquire path. Allow whitespace and comments between steps.
        let gap = #"\s*(?://[^\r\n]*[\r\n]+\s*)*"#
        let steps = [
            #"(?m)^\s*guard\s+let\s+parked\s*=\s*resumePool\.removeValue\(\s*forKey:\s*id\s*\)\s*,\s*parked\.generation\s*==\s*target\.generation\s+else\s*\{"#,
            #"guard\s+target\.control\.resume\(\s*\)\s*else\s*\{\s*return\s+false\s*\}"#,
            #"update\s*\(\s*id\s*\)\s*\{\s*\$0\.isPaused\s*=\s*false(?:\s*;\s*|\s+)\$0\.resumeSlotWaitGeneration\s*=\s*nil\s*;?\s*\}"#,
            #"resumeConversionLane\(\s*id\s*,\s*generation:\s*target\.generation\s*\)"#,
            #"return\s+true\s*\}"#
        ]
        return resumeBody.range(of: steps.joined(separator: gap), options: .regularExpression) != nil
    }

    private func queueManagerSource() throws -> String {
        try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("MoongateCore")
            .appendingPathComponent("Pipeline")
            .appendingPathComponent("PipelineRunner.swift"))
    }

    private func workspaceModelSource() throws -> String {
        try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("Moongate")
            .appendingPathComponent("LibraryWorkspaceModel.swift"))
    }

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func functionBody(named name: String, in source: String) -> String? {
        let declarations = [
            "private static func \(name)(",
            "private func \(name)(",
            "func \(name)(",
            "private var \(name):",
            "private var \(name) ",
            "var \(name):",
            "var \(name) "
        ]
        guard let declaration = declarations.compactMap({ source.range(of: $0) }).first else { return nil }
        guard let openingBrace = source[declaration.lowerBound...].firstIndex(of: "{") else { return nil }

        var depth = 0
        var cursor = openingBrace
        while cursor < source.endIndex {
            switch source[cursor] {
            case "{":
                depth += 1
            case "}":
                depth -= 1
                if depth == 0 {
                    return String(source[openingBrace...cursor])
                }
            default:
                break
            }
            cursor = source.index(after: cursor)
        }
        return nil
    }
}
