import Foundation
import XCTest
@testable import MoongateCore

/// 歌曲识别回归（12-14）：日文 MV 标题不被认成歌 → 开着 VAD 识别 → silero 把演唱判成非语音，
/// 178 s 的歌只剩一句。两道修复：标题标记补 CJK 说法；与标题无关的 VAD 安全网。
final class VADFallbackTests: XCTestCase {
    private let reproTitle = "TVアニメ『ヤニねこ』「なんもねえ 〜住人大合唱ver.〜」ミュージックビデオ｜ヤニねこオールスターズ(夏吉ゆうこ、松岡美里、船戸 [ZS1VWzarDHg]"

    // MARK: - 标题标记

    func testReproTitleIsLyricsProfileWithVADOff() {
        let video = URL(fileURLWithPath: "/tmp/\(reproTitle).mp4")
        for language in ["ja", "auto"] {
            let profile = ASRPromptBuilder.recognitionProfile(videoURL: video, languageCode: language)
            XCTAssertEqual(profile, .lyricsHighQuality, language)
            XCTAssertFalse(ASRPromptBuilder.vadEnabled(for: profile))
        }
    }

    func testCJKMusicVideoTitlesAreLyricsProfile() {
        let titles: [(String, String)] = [
            ("米津玄師 - KICK BACK ミュージッククリップ", "ja"),
            ("【MV】群青 ⧸ YOASOBI", "ja"),
            ("夜に駆ける [MV]", "ja"),
            ("アイドル (MV)", "ja"),
            ("周杰伦 晴天 官方MV", "zh"),
            ("周杰倫【告白氣球】音樂錄影帶", "zh"),
            ("孤勇者 歌曲 完整版", "zh"),
            ("英雄联盟 主题曲", "zh"),
            ("某动画 片头曲 完整版", "zh"),
            ("后来 翻唱", "zh"),
            ("チェンソーマン 主題歌", "ja"),
            ("弾き語り 春泥棒", "ja"),
            ("IU 아이유 뮤직비디오", "ko"),
            ("아이유 노래 모음", "ko"),
            ("Dynamite 커버곡", "ko"),
            ("Artist - Song (Lyric Video)", "en"),
            ("Artist Song music clip", "en"),
        ]
        for (title, language) in titles {
            let video = URL(fileURLWithPath: "/tmp/\(title).mp4")
            XCTAssertEqual(
                ASRPromptBuilder.recognitionProfile(videoURL: video, languageCode: language),
                .lyricsHighQuality,
                title
            )
        }
    }

    func testTalkAndInterviewTitlesKeepSpeechProfile() {
        let titles: [(String, String)] = [
            ("TVアニメ『ヤニねこ』 声優インタビュー", "ja"),
            ("アニメ業界の未来について 講演", "ja"),
            ("新番动画 制作人访谈", "zh"),
            ("旅行中的小插曲 vlog", "zh"),
            ("Dario Amodei Is TIME’s 2026 Person of the Year", "en"),
            ("MVP 发布会 全程回顾", "zh"),
            ("TEDxNagoyaU 幸せについて", "ja"),
            ("세바시 강연 칭찬하는 법", "ko"),
            ("아이폰 커버 추천", "ko"),
            ("커버레터 쓰는 법", "ko"),
        ]
        for (title, language) in titles {
            let video = URL(fileURLWithPath: "/tmp/\(title).mp4")
            XCTAssertEqual(
                ASRPromptBuilder.recognitionProfile(videoURL: video, languageCode: language),
                .speech,
                title
            )
        }
    }

    func testStandaloneMVMarkerNeedsNonAlphanumericNeighbours() {
        XCTAssertTrue(MusicTitleMarkers.containsStandaloneMV("【mv】群青"))
        XCTAssertTrue(MusicTitleMarkers.containsStandaloneMV("官方mv"))
        XCTAssertTrue(MusicTitleMarkers.containsStandaloneMV("mv】"))
        XCTAssertTrue(MusicTitleMarkers.containsStandaloneMV("song mv.mp4"))
        XCTAssertFalse(MusicTitleMarkers.containsStandaloneMV("mvp 发布会"))
        XCTAssertFalse(MusicTitleMarkers.containsStandaloneMV("mvn 教程"))
        XCTAssertFalse(MusicTitleMarkers.containsStandaloneMV("2mv"))
        XCTAssertFalse(MusicTitleMarkers.containsStandaloneMV("m"))
    }

    func testTimingDetectorPrefersMusicVideoOverAnimeMarker() {
        XCTAssertEqual(
            SubtitleTimingProfileDetector.detect(fileName: "\(reproTitle).mp4", cues: [], languageCode: "ja"),
            .japaneseLyrics
        )
        XCTAssertEqual(SubtitleTimingProfileDetector.detect(fileName: "TVアニメ 主題歌.mp4", cues: [], languageCode: "ja"), .japaneseLyrics)
        XCTAssertEqual(SubtitleTimingProfileDetector.detect(fileName: "周杰伦 晴天 官方MV.mp4", cues: [], languageCode: "zh"), .lyrics)
        // 只有アニメ、没有音乐标记：仍是动漫档。
        XCTAssertEqual(SubtitleTimingProfileDetector.detect(fileName: "TVアニメ『ヤニねこ』 声優インタビュー.mp4", cues: [], languageCode: "ja"), .anime)
        XCTAssertEqual(SubtitleTimingProfileDetector.detect(fileName: "アニメ OP.mp4", cues: []), .anime)
    }

    func testMusicTitleMarkersMatchCrossPlatformFixture() throws {
        let fixture = try loadFixtureSection("musicTitleMarkers")
        XCTAssertEqual(MusicTitleMarkers.markers, try XCTUnwrap(fixture["markers"] as? [String]))
    }

    // MARK: - VAD 安全网（纯函数）

    func testRetryDecisionFiresOnReproNumbers() {
        // 实测：178 s，开 VAD 1 段 0.86 s、3 token。
        let vad = ASRRecognizedContentStats(speechSpanSeconds: 0.86, wordCount: 3, distinctSegmentTextCount: 1, qualityIssues: [])
        XCTAssertTrue(ASRVADFallbackPolicy.shouldRetryWithoutVAD(audioDurationSeconds: 178, vadResult: vad))
    }

    func testRetryDecisionDoesNotFireForSpeech() {
        // 英文访谈前 60 s 实测：覆盖 59.8 s、182 token。
        let interview = ASRRecognizedContentStats(speechSpanSeconds: 59.8, wordCount: 182, distinctSegmentTextCount: 13, qualityIssues: [])
        XCTAssertFalse(ASRVADFallbackPolicy.shouldRetryWithoutVAD(audioDurationSeconds: 60, vadResult: interview))
        // 稀疏说话（10 分钟里只说了 1.5 分钟）：覆盖 15% 但 15 token/分钟，不重跑。
        let sparse = ASRRecognizedContentStats(speechSpanSeconds: 90, wordCount: 150, distinctSegmentTextCount: 20, qualityIssues: [])
        XCTAssertFalse(ASRVADFallbackPolicy.shouldRetryWithoutVAD(audioDurationSeconds: 600, vadResult: sparse))
        // 30 s 以下的短片不重跑。
        let short = ASRRecognizedContentStats(speechSpanSeconds: 0, wordCount: 0, distinctSegmentTextCount: 0, qualityIssues: [])
        XCTAssertFalse(ASRVADFallbackPolicy.shouldRetryWithoutVAD(audioDurationSeconds: 29, vadResult: short))
        // 覆盖低但内容密（字很多）：不重跑。
        let dense = ASRRecognizedContentStats(speechSpanSeconds: 20, wordCount: 200, distinctSegmentTextCount: 10, qualityIssues: [])
        XCTAssertFalse(ASRVADFallbackPolicy.shouldRetryWithoutVAD(audioDurationSeconds: 180, vadResult: dense))
    }

    func testAcceptDecisionTakesReproVADOffResult() {
        let vad = ASRRecognizedContentStats(speechSpanSeconds: 0.86, wordCount: 3, distinctSegmentTextCount: 1, qualityIssues: [])
        // 实测关 VAD：20 段、覆盖 139.9 s、268 token、无质量问题。
        let off = ASRRecognizedContentStats(speechSpanSeconds: 139.9, wordCount: 268, distinctSegmentTextCount: 20, qualityIssues: [])
        XCTAssertTrue(ASRVADFallbackPolicy.shouldAcceptVADOffResult(audioDurationSeconds: 178, vadResult: vad, vadOffResult: off))
    }

    func testAcceptDecisionRejectsHallucinationOnQuietVideo() {
        let vad = ASRRecognizedContentStats(speechSpanSeconds: 0, wordCount: 0, distinctSegmentTextCount: 0, qualityIssues: [])
        // 安静视频关 VAD：每 30 s 一句「ご視聴ありがとうございました」→ 覆盖很高但内容是幻觉。
        let looped = ASRRecognizedContentStats(speechSpanSeconds: 170, wordCount: 60, distinctSegmentTextCount: 1, qualityIssues: ["phraseLoop"])
        XCTAssertFalse(ASRVADFallbackPolicy.shouldAcceptVADOffResult(audioDurationSeconds: 178, vadResult: vad, vadOffResult: looped))
        // 没被标循环，但只有两句、字太少。
        let twoLines = ASRRecognizedContentStats(speechSpanSeconds: 58, wordCount: 16, distinctSegmentTextCount: 1, qualityIssues: [])
        XCTAssertFalse(ASRVADFallbackPolicy.shouldAcceptVADOffResult(audioDurationSeconds: 60, vadResult: vad, vadOffResult: twoLines))
        // 字够多、覆盖够，但被标语言/文字不符。
        let mismatch = ASRRecognizedContentStats(speechSpanSeconds: 150, wordCount: 300, distinctSegmentTextCount: 20, qualityIssues: ["scriptMismatch"])
        XCTAssertFalse(ASRVADFallbackPolicy.shouldAcceptVADOffResult(audioDurationSeconds: 178, vadResult: vad, vadOffResult: mismatch))
        // 覆盖几乎没变多。
        let sameSpan = ASRRecognizedContentStats(speechSpanSeconds: 20, wordCount: 300, distinctSegmentTextCount: 20, qualityIssues: [])
        XCTAssertFalse(ASRVADFallbackPolicy.shouldAcceptVADOffResult(audioDurationSeconds: 178, vadResult: vad, vadOffResult: sameSpan))
    }

    func testAcceptDecisionDoesNotRejectOnLowConfidenceAlone() {
        // 演唱的词概率天然偏低：isLowConfidence 不在拒绝条件里（低置信由「识别可能不可靠」提示兜底）。
        let vad = ASRRecognizedContentStats(speechSpanSeconds: 0.86, wordCount: 3, distinctSegmentTextCount: 1, qualityIssues: [])
        let lowConfidence = ASRRecognizedContentStats(speechSpanSeconds: 140, wordCount: 268, distinctSegmentTextCount: 20, qualityIssues: ["stretchedLowConfidenceCJKToken"])
        XCTAssertTrue(ASRVADFallbackPolicy.shouldAcceptVADOffResult(audioDurationSeconds: 178, vadResult: vad, vadOffResult: lowConfidence))
    }

    func testContentStatsMergeOverlappingSegments() {
        let transcript = makeTranscript(id: "t", segments: [
            ("一", 0, 2), ("二", 1, 3), ("一", 10, 12),
        ], wordsPerSegment: 2)
        let stats = ASRRecognizedContentStats(transcript: transcript, qualityIssues: [])
        XCTAssertEqual(stats.speechSpanSeconds, 5, accuracy: 1e-9)
        XCTAssertEqual(stats.wordCount, 6)
        XCTAssertEqual(stats.distinctSegmentTextCount, 2)
    }

    func testVADFallbackConstantsMatchCrossPlatformFixture() throws {
        let fixture = try loadFixtureSection("vadFallback")
        func double(_ key: String) throws -> Double {
            try XCTUnwrap((fixture[key] as? NSNumber)?.doubleValue, "fixture missing \(key)")
        }
        func int(_ key: String) throws -> Int {
            try XCTUnwrap((fixture[key] as? NSNumber)?.intValue, "fixture missing \(key)")
        }
        XCTAssertEqual(ASRVADFallbackPolicy.minimumAudioSeconds, try double("minimumAudioSeconds"))
        XCTAssertEqual(ASRVADFallbackPolicy.lostAudioCoverageCeiling, try double("lostAudioCoverageCeiling"))
        XCTAssertEqual(ASRVADFallbackPolicy.lostAudioWordsPerMinuteCeiling, try double("lostAudioWordsPerMinuteCeiling"))
        XCTAssertEqual(ASRVADFallbackPolicy.minimumCoverageGain, try double("minimumCoverageGain"))
        XCTAssertEqual(ASRVADFallbackPolicy.minimumWordGainFactor, try double("minimumWordGainFactor"))
        XCTAssertEqual(ASRVADFallbackPolicy.minimumAdditionalWords, try int("minimumAdditionalWords"))
        XCTAssertEqual(ASRVADFallbackPolicy.minimumDistinctSegments, try int("minimumDistinctSegments"))
        XCTAssertEqual(
            ASRVADFallbackPolicy.hallucinationIssues,
            Set(try XCTUnwrap(fixture["hallucinationIssues"] as? [String]))
        )
    }

    // MARK: - WAV 时长

    func testWAVDurationReadsHeader() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("a.wav")
        try writeWAV(to: url, seconds: 178, byteRate: 100)
        XCTAssertEqual(try XCTUnwrap(ASRWAVInfo.durationSeconds(of: url)), 178, accuracy: 1e-9)

        let notWAV = directory.appendingPathComponent("b.wav")
        try Data("wav fixture".utf8).write(to: notWAV)
        XCTAssertNil(ASRWAVInfo.durationSeconds(of: notWAV))
        XCTAssertNil(ASRWAVInfo.durationSeconds(of: directory.appendingPathComponent("missing.wav")))
    }

    // MARK: - 生成器接线

    func testGeneratorRetriesWithoutVADWhenSongIsLostAndUsesRicherResult() async throws {
        let env = try GeneratorEnvironment()
        defer { env.cleanUp() }
        let recognizer = VADAwareRecognizer(
            vadOn: makeTranscript(id: "vad", segments: [("何もない", 1.12, 1.98)], wordsPerSegment: 3),
            vadOff: richSongTranscript()
        )
        let generator = env.generator(recognizer: recognizer)

        let output = try await generator.generateSourceSubtitle(videoFile: env.video, languageCode: "ja", control: nil) { _ in }
        let cues = parseSRT(try String(contentsOf: output.url, encoding: .utf8))

        XCTAssertGreaterThan(cues.count, 10)
        XCTAssertEqual(recognizer.requests.map(\.vadEnabled), [true, false])
        XCTAssertEqual(recognizer.requests.map(\.recognitionProfile), [.speech, .speech])
        XCTAssertEqual(recognizer.requests.map { $0.languageCode ?? "" }, ["ja", "ja"])
        XCTAssertNotEqual(recognizer.requests[0].cacheKey, recognizer.requests[1].cacheKey)
        XCTAssertEqual(output.confidence?.isLowQuality, false)
    }

    func testGeneratorFallbackRecordsUsedAndRejectedDiagnostics() async throws {
        let env = try GeneratorEnvironment()
        defer { env.cleanUp() }
        let lost = makeTranscript(id: "vad", segments: [("何もない", 1.12, 1.98)], wordsPerSegment: 3)
        let request = ASRRequest(
            audioURL: env.audioURL,
            languageCode: "ja",
            modelID: "whisper.cpp:test",
            vadEnabled: true,
            vadModelPath: env.vadModel.path,
            cacheKey: "vad-on"
        )
        try writeWAV(to: env.audioURL, seconds: 178, byteRate: 100)

        let used = try await env.generator(recognizer: VADAwareRecognizer(vadOn: lost, vadOff: richSongTranscript()))
            .vadFallbackIfNeeded(
                transcript: lost, qualitySummary: lost.qualitySummary!, request: request,
                videoFile: env.video, audioURL: env.audioURL, promptMetadata: nil,
                languageHintCode: nil, control: nil, progress: { _ in })
        XCTAssertEqual(used?.transcript.backendDiagnostics["vadFallback"], "used")
        XCTAssertEqual(used?.request.vadEnabled, false)

        let rejected = try await env.generator(recognizer: VADAwareRecognizer(vadOn: lost, vadOff: loopedHallucination()))
            .vadFallbackIfNeeded(
                transcript: lost, qualitySummary: lost.qualitySummary!, request: request,
                videoFile: env.video, audioURL: env.audioURL, promptMetadata: nil,
                languageHintCode: nil, control: nil, progress: { _ in })
        XCTAssertEqual(rejected?.transcript.backendDiagnostics["vadFallback"], "rejected")
        XCTAssertEqual(rejected?.transcript.id, "vad")
        XCTAssertEqual(rejected?.request.vadEnabled, true)
    }

    func testGeneratorKeepsVADResultWhenVADOffOutputIsHallucinated() async throws {
        let env = try GeneratorEnvironment()
        defer { env.cleanUp() }
        let recognizer = VADAwareRecognizer(
            vadOn: makeTranscript(id: "vad", segments: [("何もない", 1.12, 1.98)], wordsPerSegment: 3),
            vadOff: loopedHallucination()
        )
        let output = try await env.generator(recognizer: recognizer)
            .generateSourceSubtitle(videoFile: env.video, languageCode: "ja", control: nil) { _ in }
        let cues = parseSRT(try String(contentsOf: output.url, encoding: .utf8))

        XCTAssertEqual(recognizer.requests.map(\.vadEnabled), [true, false])
        // 保留开 VAD 的那一句（关 VAD 的循环幻觉有 12 句）。
        XCTAssertEqual(cues.count, 1)
    }

    func testGeneratorDoesNotRetryForNormalSpeech() async throws {
        let env = try GeneratorEnvironment(seconds: 60)
        defer { env.cleanUp() }
        let speech = makeTranscript(
            id: "speech",
            segments: (0..<13).map { (index: Int) -> (String, Double, Double) in
                let start = Double(index) * 4.6
                return ("これは\(index)番目の文です", start, start + 4.6)
            },
            wordsPerSegment: 14
        )
        let recognizer = VADAwareRecognizer(vadOn: speech, vadOff: richSongTranscript())
        _ = try await env.generator(recognizer: recognizer)
            .generateSourceSubtitle(videoFile: env.video, languageCode: "ja", control: nil) { _ in }

        XCTAssertEqual(recognizer.requests.map(\.vadEnabled), [true])
    }

    func testGeneratorDoesNotRetryWithoutVADModel() async throws {
        let env = try GeneratorEnvironment()
        defer { env.cleanUp() }
        try FileManager.default.removeItem(at: env.vadModel)
        let recognizer = VADAwareRecognizer(
            vadOn: makeTranscript(id: "vad", segments: [("何もない", 1.12, 1.98)], wordsPerSegment: 3),
            vadOff: richSongTranscript()
        )
        _ = try await env.generator(recognizer: recognizer)
            .generateSourceSubtitle(videoFile: env.video, languageCode: "ja", control: nil) { _ in }

        XCTAssertEqual(recognizer.requests.count, 1)
    }

    func testGeneratorUsesLyricsProfileForMusicVideoTitleWithoutRetry() async throws {
        let env = try GeneratorEnvironment(videoName: "\(reproTitle).mp4")
        defer { env.cleanUp() }
        let recognizer = VADAwareRecognizer(
            vadOn: makeTranscript(id: "vad", segments: [("何もない", 1.12, 1.98)], wordsPerSegment: 3),
            vadOff: richSongTranscript()
        )
        _ = try await env.generator(recognizer: recognizer)
            .generateSourceSubtitle(videoFile: env.video, languageCode: "ja", control: nil) { _ in }

        XCTAssertEqual(recognizer.requests.map(\.vadEnabled), [false])
        XCTAssertEqual(recognizer.requests.first?.recognitionProfile, .lyricsHighQuality)
    }

    func testGeneratorFallbackPropagatesCancellation() async throws {
        let env = try GeneratorEnvironment()
        defer { env.cleanUp() }
        let control = TaskControlToken()
        let recognizer = VADAwareRecognizer(
            vadOn: makeTranscript(id: "vad", segments: [("何もない", 1.12, 1.98)], wordsPerSegment: 3),
            vadOff: richSongTranscript(),
            onVADOff: { control.cancel() }
        )
        do {
            _ = try await env.generator(recognizer: recognizer)
                .generateSourceSubtitle(videoFile: env.video, languageCode: "ja", control: control) { _ in }
            XCTFail("expected cancellation")
        } catch MoongateError.cancelled {
            XCTAssertEqual(recognizer.requests.map(\.vadEnabled), [true, false])
        } catch {
            XCTFail("expected MoongateError.cancelled, got \(error)")
        }
    }

    func testActivityCancellationDoesNotPublishSourceSubtitle() async throws {
        for (outcome, hadSource) in [
            (PublicationActivityDetector.Outcome.queueCancellation, true),
            (.stopThenReturn, false)
        ] {
            let env = try GeneratorEnvironment(videoName: "Synthetic Song (Official Music Video).mp4")
            defer { env.cleanUp() }
            let transcript = richSongTranscript()
            XCTAssertEqual(ASRTranscriptMapper.detectedTimingProfile(
                of: transcript, fileName: env.video.lastPathComponent), .japaneseLyrics)
            let recognizer = VADAwareRecognizer(vadOn: transcript, vadOff: transcript)
            let generator = env.generator(
                recognizer: recognizer, audioActivityDetector: PublicationActivityDetector(outcome: outcome))
            let control = TaskControlToken()
            let source = ASRTranscriptMapper.localASRSourceSRTURL(videoURL: env.video, languageCode: "ja")
            let original = Data("1\n00:00:01,000 --> 00:00:02,000\n以前の字幕\n".utf8)
            if hadSource { try original.write(to: source) }

            do {
                _ = try await generator.generateSourceSubtitle(
                    videoFile: env.video, languageCode: "ja", control: control) { _ in }
                XCTFail("expected queue cancellation")
            } catch MoongateError.cancelled {
                // Propagated from the detector, or observed before publication.
            } catch {
                XCTFail("expected MoongateError.cancelled, got \(error)")
            }

            XCTAssertEqual(control.isCancelled, !hadSource)
            XCTAssertEqual(recognizer.requests.count, 1)
            let visibleSources = try FileManager.default.contentsOfDirectory(at: env.directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "srt" }
                .map(\.lastPathComponent)
            XCTAssertEqual(visibleSources, hadSource ? [source.lastPathComponent] : [])
            if hadSource { XCTAssertEqual(try Data(contentsOf: source), original) }
        }
    }

    func testCancelledSwiftTaskDoesNotPublishAfterActivityReturns() async throws {
        let env = try GeneratorEnvironment(videoName: "Synthetic Song (Official Music Video).mp4")
        defer { env.cleanUp() }
        let transcript = richSongTranscript()
        let recognizer = VADAwareRecognizer(vadOn: transcript, vadOff: transcript)
        let generator = env.generator(
            recognizer: recognizer,
            audioActivityDetector: PublicationActivityDetector(outcome: .cancelSwiftTaskThenReturn))
        let input = env.video
        let job = Task {
            try await generator.generateSourceSubtitle(videoFile: input, languageCode: "ja", control: nil) { _ in }
        }
        do {
            _ = try await job.value
            XCTFail("expected Swift task cancellation")
        } catch is CancellationError {
            // Some detectors can return a result despite being cancelled.
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }

        XCTAssertEqual(recognizer.requests.count, 1)
        let visibleSources = try FileManager.default.contentsOfDirectory(
            at: env.directory, includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "srt" }
        XCTAssertTrue(visibleSources.isEmpty)
    }

    func testOrdinaryActivityFailureStillPublishesSourceSubtitle() async throws {
        let env = try GeneratorEnvironment(videoName: "Synthetic Song (Official Music Video).mp4")
        defer { env.cleanUp() }
        let transcript = richSongTranscript()
        let recognizer = VADAwareRecognizer(vadOn: transcript, vadOff: transcript)
        let output = try await env.generator(recognizer: recognizer).generateSourceSubtitle(
            videoFile: env.video, languageCode: "ja", control: TaskControlToken()) { _ in }
        let expected = ASRTranscriptMapper.sourceCues(from: transcript, fileName: env.video.lastPathComponent)

        XCTAssertEqual(recognizer.requests.count, 1)
        XCTAssertFalse(expected.isEmpty)
        let language = ASRTranscriptMapper.scriptCorrectedLanguageCode(
            candidate: transcript.languageCode, subtitleText: expected.map(\.text).joined(separator: "\n"))
        XCTAssertEqual(output.url, ASRTranscriptMapper.localASRSourceSRTURL(videoURL: env.video, languageCode: language))
        XCTAssertEqual(try Data(contentsOf: output.url), Data(serializeSRT(expected).utf8))
    }

    func testGeneratorKeepsVADResultWhenVADOffPassFails() async throws {
        let env = try GeneratorEnvironment()
        defer { env.cleanUp() }
        let recognizer = VADAwareRecognizer(
            vadOn: makeTranscript(id: "vad", segments: [("何もない", 1.12, 1.98)], wordsPerSegment: 3),
            vadOff: richSongTranscript(),
            vadOffError: WhisperCppRecognizerError.processFailed(status: 1, stderrTail: "boom")
        )
        let output = try await env.generator(recognizer: recognizer)
            .generateSourceSubtitle(videoFile: env.video, languageCode: "ja", control: nil) { _ in }
        let cues = parseSRT(try String(contentsOf: output.url, encoding: .utf8))

        XCTAssertEqual(recognizer.requests.map(\.vadEnabled), [true, false])
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(output.vadFallback, "failed")
    }

    func testGeneratorReportsVADFallbackOutcomeOnResult() async throws {
        let env = try GeneratorEnvironment()
        defer { env.cleanUp() }
        let lost = makeTranscript(id: "vad", segments: [("何もない", 1.12, 1.98)], wordsPerSegment: 3)
        let used = try await env.generator(recognizer: VADAwareRecognizer(vadOn: lost, vadOff: richSongTranscript()))
            .generateSourceSubtitle(videoFile: env.video, languageCode: "ja", control: nil) { _ in }
        XCTAssertEqual(used.vadFallback, "used")

        let speechEnv = try GeneratorEnvironment(seconds: 60)
        defer { speechEnv.cleanUp() }
        let speech = makeTranscript(
            id: "speech",
            segments: (0..<13).map { (index: Int) -> (String, Double, Double) in
                let start = Double(index) * 4.6
                return ("これは\(index)番目の文です", start, start + 4.6)
            },
            wordsPerSegment: 14
        )
        let untouched = try await speechEnv.generator(recognizer: VADAwareRecognizer(vadOn: speech, vadOff: richSongTranscript()))
            .generateSourceSubtitle(videoFile: speechEnv.video, languageCode: "ja", control: nil) { _ in }
        XCTAssertNil(untouched.vadFallback)
    }

    // MARK: - VAD 什么都没留下（空转写）

    func testGeneratorRescuesEmptyVADResultWithVADOffPass() async throws {
        let env = try GeneratorEnvironment()
        defer { env.cleanUp() }
        let recognizer = VADAwareRecognizer(
            vadOn: makeTranscript(id: "unused", segments: [], wordsPerSegment: 1),
            vadOff: richSongTranscript(),
            vadOnError: WhisperCppRecognizerError.emptyTranscript
        )
        let output = try await env.generator(recognizer: recognizer)
            .generateSourceSubtitle(videoFile: env.video, languageCode: "ja", control: nil) { _ in }
        let cues = parseSRT(try String(contentsOf: output.url, encoding: .utf8))

        XCTAssertEqual(recognizer.requests.map(\.vadEnabled), [true, false])
        XCTAssertGreaterThan(cues.count, 10)
        XCTAssertEqual(output.vadFallback, "used")
    }

    func testGeneratorRethrowsEmptyTranscriptWhenVADOffPassIsHallucinated() async throws {
        let env = try GeneratorEnvironment()
        defer { env.cleanUp() }
        let recognizer = VADAwareRecognizer(
            vadOn: makeTranscript(id: "unused", segments: [], wordsPerSegment: 1),
            vadOff: loopedHallucination(),
            vadOnError: WhisperCppRecognizerError.emptyTranscript
        )
        await assertThrowsEmptyTranscript {
            _ = try await env.generator(recognizer: recognizer)
                .generateSourceSubtitle(videoFile: env.video, languageCode: "ja", control: nil) { _ in }
        }
        XCTAssertEqual(recognizer.requests.map(\.vadEnabled), [true, false])
    }

    func testGeneratorRethrowsEmptyTranscriptWhenVADOffPassFails() async throws {
        let env = try GeneratorEnvironment()
        defer { env.cleanUp() }
        let recognizer = VADAwareRecognizer(
            vadOn: makeTranscript(id: "unused", segments: [], wordsPerSegment: 1),
            vadOff: richSongTranscript(),
            vadOnError: WhisperCppRecognizerError.emptyTranscript,
            vadOffError: WhisperCppRecognizerError.processFailed(status: 1, stderrTail: "boom")
        )
        await assertThrowsEmptyTranscript {
            _ = try await env.generator(recognizer: recognizer)
                .generateSourceSubtitle(videoFile: env.video, languageCode: "ja", control: nil) { _ in }
        }
        XCTAssertEqual(recognizer.requests.map(\.vadEnabled), [true, false])
    }

    func testGeneratorDoesNotRetryEmptyVADResultOnShortClipOrWithoutVADModel() async throws {
        let short = try GeneratorEnvironment(seconds: 20)
        defer { short.cleanUp() }
        let shortRecognizer = VADAwareRecognizer(
            vadOn: makeTranscript(id: "unused", segments: [], wordsPerSegment: 1),
            vadOff: richSongTranscript(),
            vadOnError: WhisperCppRecognizerError.emptyTranscript
        )
        await assertThrowsEmptyTranscript {
            _ = try await short.generator(recognizer: shortRecognizer)
                .generateSourceSubtitle(videoFile: short.video, languageCode: "ja", control: nil) { _ in }
        }
        XCTAssertEqual(shortRecognizer.requests.map(\.vadEnabled), [true])

        let noVAD = try GeneratorEnvironment()
        defer { noVAD.cleanUp() }
        try FileManager.default.removeItem(at: noVAD.vadModel)
        let noVADRecognizer = VADAwareRecognizer(
            vadOn: makeTranscript(id: "unused", segments: [], wordsPerSegment: 1),
            vadOff: richSongTranscript(),
            vadOnError: WhisperCppRecognizerError.emptyTranscript
        )
        await assertThrowsEmptyTranscript {
            _ = try await noVAD.generator(recognizer: noVADRecognizer)
                .generateSourceSubtitle(videoFile: noVAD.video, languageCode: "ja", control: nil) { _ in }
        }
        XCTAssertEqual(noVADRecognizer.requests.count, 1)
    }

    // MARK: - 缓存：重跑同一视频两遍都命中缓存

    func testRerunHitsTranscriptCacheForBothPasses() async throws {
        let env = try GeneratorEnvironment()
        defer { env.cleanUp() }
        let runner = VADSwitchingCommandRunner()
        let recognizer = try env.whisperRecognizer(runner: runner)

        let first = try await env.generator(recognizer: recognizer)
            .generateSourceSubtitle(videoFile: env.video, languageCode: "ja", control: nil) { _ in }
        XCTAssertEqual(first.vadFallback, "used")
        XCTAssertEqual(runner.vadFlags, [true, false])

        let second = try await env.generator(recognizer: recognizer)
            .generateSourceSubtitle(videoFile: env.video, languageCode: "ja", control: nil) { _ in }
        XCTAssertEqual(second.vadFallback, "used")
        XCTAssertEqual(runner.vadFlags, [true, false], "a rerun must reuse both cached passes")
        XCTAssertEqual(
            try String(contentsOf: first.url, encoding: .utf8),
            try String(contentsOf: second.url, encoding: .utf8)
        )
    }

    /// whisper-cli 开 VAD 时输出 `"transcription": []`（实测 40 s 纯音），真解析器抛 emptyTranscript，
    /// 安全网接住并采用关 VAD 的结果。
    func testRealParserEmptyVADOutputIsRescued() async throws {
        let env = try GeneratorEnvironment()
        defer { env.cleanUp() }
        let runner = VADSwitchingCommandRunner(emptyWhenVAD: true)
        let output = try await env.generator(recognizer: try env.whisperRecognizer(runner: runner))
            .generateSourceSubtitle(videoFile: env.video, languageCode: "ja", control: nil) { _ in }

        XCTAssertEqual(runner.vadFlags, [true, false])
        XCTAssertEqual(output.vadFallback, "used")
        XCTAssertGreaterThan(parseSRT(try String(contentsOf: output.url, encoding: .utf8)).count, 10)
    }

    private func assertThrowsEmptyTranscript(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("expected emptyTranscript", file: file, line: line)
        } catch WhisperCppRecognizerError.emptyTranscript {
        } catch {
            XCTFail("expected emptyTranscript, got \(error)", file: file, line: line)
        }
    }

    // MARK: - Helpers

    private func richSongTranscript() -> ASRTranscript {
        makeTranscript(
            id: "vad-off",
            segments: (0..<20).map { (index: Int) -> (String, Double, Double) in
                let start = 1 + Double(index) * 7
                return ("歌詞の\(index)行目 終わってる", start, start + 6.5)
            },
            wordsPerSegment: 13
        )
    }

    private func loopedHallucination() -> ASRTranscript {
        makeTranscript(
            id: "vad-off-loop",
            segments: (0..<12).map { (index: Int) -> (String, Double, Double) in
                let start = Double(index) * 14.8
                return ("ご視聴ありがとうございました", start, start + 14)
            },
            wordsPerSegment: 5
        )
    }

    private func makeTranscript(id: String, segments: [(String, Double, Double)], wordsPerSegment: Int) -> ASRTranscript {
        var words: [ASRWord] = []
        for (segmentIndex, (_, start, end)) in segments.enumerated() {
            let step = (end - start) / Double(wordsPerSegment)
            for index in 0..<wordsPerSegment {
                words.append(ASRWord(
                    text: "語\(segmentIndex * 100 + index)",
                    startSeconds: start + Double(index) * step,
                    endSeconds: start + Double(index + 1) * step,
                    probability: 0.9
                ))
            }
        }
        let asrSegments = segments.map { ASRSegment(text: $0.0, startSeconds: $0.1, endSeconds: $0.2) }
        return ASRTranscript(
            id: id,
            languageCode: "ja",
            durationSeconds: segments.map(\.2).max(),
            words: words,
            sourceModelID: "whisper.cpp:test",
            segments: asrSegments,
            qualitySummary: LocalASRConfidence.assess(words: words, segments: asrSegments, languageCode: "ja", requestedLanguageCode: "ja")
        )
    }

    private func loadFixtureSection(_ section: String) throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tests/fixtures/whisper-timing-constants.json")
        let data = try Data(contentsOf: url)
        let fixture = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(fixture[section] as? [String: Any], "fixture missing section \(section)")
    }
}

private func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("moongate-vad-fallback-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// 写一个只有头和静音数据的 PCM WAV；byteRate 故意很小，避免测试写几 MB 文件。
private func writeWAV(to url: URL, seconds: Double, byteRate: UInt32) throws {
    let dataSize = UInt32(seconds * Double(byteRate))
    var data = Data()
    func append(_ string: String) { data.append(contentsOf: Array(string.utf8)) }
    func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    append("RIFF"); append32(36 + dataSize); append("WAVE")
    append("fmt "); append32(16); append16(1); append16(1); append32(byteRate / 2); append32(byteRate)
    append16(2); append16(16)
    append("data"); append32(dataSize)
    data.append(Data(count: Int(dataSize)))
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
}

private struct GeneratorEnvironment {
    let directory: URL
    let video: URL
    let ffmpeg: URL
    let vadModel: URL
    let seconds: Double
    var workDirectory: URL { directory.appendingPathComponent("work", isDirectory: true) }
    var audioURL: URL { directory.appendingPathComponent("direct.wav") }

    init(seconds: Double = 178, videoName: String = "clip.mp4") throws {
        directory = try makeTemporaryDirectory()
        video = directory.appendingPathComponent(videoName)
        ffmpeg = directory.appendingPathComponent("ffmpeg")
        vadModel = directory.appendingPathComponent("ggml-silero.bin")
        self.seconds = seconds
        try Data("video fixture".utf8).write(to: video)
        try Data("#!/bin/sh\n".utf8).write(to: ffmpeg)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ffmpeg.path)
        try Data("vad fixture".utf8).write(to: vadModel)
    }

    func generator(
        recognizer: any SpeechRecognizer,
        audioActivityDetector: any ASRAudioActivityDetector = FailingAudioActivityDetector()
    ) -> WhisperCppLocalASRSubtitleGenerator {
        WhisperCppLocalASRSubtitleGenerator(
            ffmpegURL: ffmpeg,
            workDirectoryURL: workDirectory,
            recognizer: recognizer,
            modelID: "whisper.cpp:test",
            vadModelURL: vadModel,
            audioActivityDetector: audioActivityDetector,
            audioExtractor: WAVWritingExtractor(seconds: seconds)
        )
    }

    /// 真实 WhisperCppSpeechRecognizer（真解析器 + 真转写缓存），whisper-cli 进程由 runner 假装。
    func whisperRecognizer(runner: any ASRCommandRunner) throws -> WhisperCppSpeechRecognizer {
        let runtime = directory.appendingPathComponent("whisper-cli")
        let model = directory.appendingPathComponent("ggml-test.bin")
        try Data("#!/bin/sh\n".utf8).write(to: runtime)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runtime.path)
        try Data("model fixture".utf8).write(to: model)
        return WhisperCppSpeechRecognizer(
            runtime: ASRRuntimeInfo(executableURL: runtime),
            modelURL: model,
            outputDirectoryURL: directory.appendingPathComponent("out", isDirectory: true),
            cacheStore: ASRTranscriptCacheStore(directoryURL: directory.appendingPathComponent("cache", isDirectory: true)),
            commandRunner: runner
        )
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }
}

private struct WAVWritingExtractor: ASRAudioExtractor {
    let seconds: Double

    func extractAudio(
        plan: ASRAudioExtractionPlan,
        control: TaskControlToken?,
        progress: @escaping @Sendable (ASRProgress) -> Void
    ) async throws -> URL {
        try writeWAV(to: plan.outputURL, seconds: seconds, byteRate: 100)
        return plan.outputURL
    }
}

private struct FailingAudioActivityDetector: ASRAudioActivityDetector {
    struct Unavailable: Error {}
    func detectActivity(audioURL: URL, ffmpegURL: URL, control: TaskControlToken?) async throws -> ASRAudioActivity {
        throw Unavailable()
    }
}

private struct PublicationActivityDetector: ASRAudioActivityDetector {
    enum Outcome: Sendable {
        case queueCancellation, stopThenReturn, cancelSwiftTaskThenReturn
    }

    let outcome: Outcome

    func detectActivity(audioURL: URL, ffmpegURL: URL, control: TaskControlToken?) async throws -> ASRAudioActivity {
        switch outcome {
        case .queueCancellation:
            throw MoongateError.cancelled
        case .stopThenReturn:
            control?.cancel()
        case .cancelSwiftTaskThenReturn:
            withUnsafeCurrentTask { task -> Void in task?.cancel() }
        }
        return ASRAudioActivity(silenceRanges: [])
    }
}

private final class VADAwareRecognizer: SpeechRecognizer, @unchecked Sendable {
    private let lock = NSLock()
    private let vadOn: ASRTranscript
    private let vadOff: ASRTranscript
    private let vadOnError: (any Error)?
    private let vadOffError: (any Error)?
    private let onVADOff: (@Sendable () -> Void)?
    private var recorded: [ASRRequest] = []

    init(
        vadOn: ASRTranscript,
        vadOff: ASRTranscript,
        vadOnError: (any Error)? = nil,
        vadOffError: (any Error)? = nil,
        onVADOff: (@Sendable () -> Void)? = nil
    ) {
        self.vadOn = vadOn
        self.vadOff = vadOff
        self.vadOnError = vadOnError
        self.vadOffError = vadOffError
        self.onVADOff = onVADOff
    }

    var requests: [ASRRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func readiness(for request: ASRRequest) async -> ASRReadiness {
        ASRReadiness(status: .ready, modelID: request.modelID, message: "ready")
    }

    func transcribe(
        _ request: ASRRequest,
        control: TaskControlToken?,
        progress: @escaping @Sendable (ASRProgress) -> Void
    ) async throws -> ASRTranscript {
        record(request)
        if !request.vadEnabled, let onVADOff {
            onVADOff()
            try await control?.gate()
        }
        if let error = request.vadEnabled ? vadOnError : vadOffError { throw error }
        return request.vadEnabled ? vadOn : vadOff
    }

    private func record(_ request: ASRRequest) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(request)
    }
}

/// 真实 WhisperCppSpeechRecognizer 用的假 whisper-cli：开 VAD 只吐 1 句（或 emptyWhenVAD 时空转写），关 VAD 吐 20 句不同的歌词，
/// 并记录每次真正「跑进程」时的 VAD 开关（命中缓存时不会被调用）。
private final class VADSwitchingCommandRunner: ASRCommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private let emptyWhenVAD: Bool
    private var flags: [Bool] = []

    init(emptyWhenVAD: Bool = false) {
        self.emptyWhenVAD = emptyWhenVAD
    }

    var vadFlags: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return flags
    }

    func runWhisper(
        plan: WhisperCppCommandPlan,
        control: TaskControlToken?,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> ASRCommandResult {
        record(plan.request.vadEnabled)
        let segments: [[String: Any]]
        if plan.request.vadEnabled {
            segments = emptyWhenVAD ? [] : [Self.segment(text: "何もない", startMS: 1120, endMS: 1980)]
        } else {
            let kana = Array("あいうえおかきくけこさしすせそたちつてとなにぬねのはひふへほまみむめもやゆよらりるれろわをん")
            segments = (0..<20).map { index in
                let words = (0..<13).map { word in String([kana[(index * 13 + word) % kana.count], kana[(index * 7 + word * 3) % kana.count]]) }
                let start = 1000 + index * 7000
                return Self.segment(words: words, startMS: start, endMS: start + 6500)
            }
        }
        try FileManager.default.createDirectory(
            at: plan.outputJSONURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let json: [String: Any] = ["result": ["language": "ja"], "transcription": segments]
        try JSONSerialization.data(withJSONObject: json).write(to: plan.outputJSONURL)
        return ASRCommandResult(status: 0, stderrTail: "")
    }

    private func record(_ vadEnabled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        flags.append(vadEnabled)
    }

    private static func segment(text: String, startMS: Int, endMS: Int) -> [String: Any] {
        segment(words: [text], startMS: startMS, endMS: endMS)
    }

    private static func segment(words: [String], startMS: Int, endMS: Int) -> [String: Any] {
        let step = (endMS - startMS) / max(words.count, 1)
        let tokens: [[String: Any]] = words.enumerated().map { index, word in
            ["text": " \(word)", "offsets": ["from": startMS + index * step, "to": startMS + (index + 1) * step]]
        }
        return [
            "text": " " + words.joined(separator: " "),
            "offsets": ["from": startMS, "to": endMS],
            "tokens": tokens,
        ]
    }
}
