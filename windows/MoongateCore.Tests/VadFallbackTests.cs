using System.Text;
using System.Text.Json;
using Moongate.Core;

namespace MoongateCore.Tests;

/// <summary>
/// 歌曲识别回归（12-14）：日文 MV 标题不被认成歌 → 开着 VAD 识别 → silero 把演唱判成非语音，178 s 的歌只剩一句。
/// 两道修复：标题标记补 CJK 说法；与标题无关的 VAD 安全网。镜像 Swift VADFallbackTests。
/// </summary>
public class VadFallbackTests
{
    private const string ReproTitle = "TVアニメ『ヤニねこ』「なんもねえ 〜住人大合唱ver.〜」ミュージックビデオ｜ヤニねこオールスターズ(夏吉ゆうこ、松岡美里、船戸 [ZS1VWzarDHg]";

    // ── 标题标记 ──

    [Fact]
    public void ReproTitleIsLyricsProfileWithVadOff()
    {
        foreach (var language in new[] { "ja", "auto" })
        {
            var profile = AsrPromptBuilder.RecognitionProfile(ReproTitle + ".mp4", language);
            Assert.Equal(AsrRecognitionProfile.LyricsHighQuality, profile);
            Assert.False(AsrPromptBuilder.VadEnabled(profile));
        }
    }

    [Theory]
    [InlineData("米津玄師 - KICK BACK ミュージッククリップ", "ja")]
    [InlineData("【MV】群青 ⧸ YOASOBI", "ja")]
    [InlineData("夜に駆ける [MV]", "ja")]
    [InlineData("アイドル (MV)", "ja")]
    [InlineData("周杰伦 晴天 官方MV", "zh")]
    [InlineData("周杰倫【告白氣球】音樂錄影帶", "zh")]
    [InlineData("孤勇者 歌曲 完整版", "zh")]
    [InlineData("英雄联盟 主题曲", "zh")]
    [InlineData("某动画 片头曲 完整版", "zh")]
    [InlineData("后来 翻唱", "zh")]
    [InlineData("チェンソーマン 主題歌", "ja")]
    [InlineData("弾き語り 春泥棒", "ja")]
    [InlineData("IU 아이유 뮤직비디오", "ko")]
    [InlineData("아이유 노래 모음", "ko")]
    [InlineData("Dynamite 커버곡", "ko")]
    [InlineData("Artist - Song (Lyric Video)", "en")]
    [InlineData("Artist Song music clip", "en")]
    public void CjkMusicVideoTitlesAreLyricsProfile(string title, string language)
    {
        Assert.Equal(AsrRecognitionProfile.LyricsHighQuality, AsrPromptBuilder.RecognitionProfile(title + ".mp4", language));
    }

    [Theory]
    [InlineData("TVアニメ『ヤニねこ』 声優インタビュー", "ja")]
    [InlineData("アニメ業界の未来について 講演", "ja")]
    [InlineData("新番动画 制作人访谈", "zh")]
    [InlineData("旅行中的小插曲 vlog", "zh")]
    [InlineData("Dario Amodei Is TIME’s 2026 Person of the Year", "en")]
    [InlineData("MVP 发布会 全程回顾", "zh")]
    [InlineData("TEDxNagoyaU 幸せについて", "ja")]
    [InlineData("세바시 강연 칭찬하는 법", "ko")]
    [InlineData("아이폰 커버 추천", "ko")]
    [InlineData("커버레터 쓰는 법", "ko")]
    public void TalkAndInterviewTitlesKeepSpeechProfile(string title, string language)
    {
        Assert.Equal(AsrRecognitionProfile.Speech, AsrPromptBuilder.RecognitionProfile(title + ".mp4", language));
    }

    [Fact]
    public void StandaloneMvMarkerNeedsNonAlphanumericNeighbours()
    {
        Assert.True(MusicTitleMarkers.ContainsStandaloneMv("【mv】群青"));
        Assert.True(MusicTitleMarkers.ContainsStandaloneMv("官方mv"));
        Assert.True(MusicTitleMarkers.ContainsStandaloneMv("mv】"));
        Assert.True(MusicTitleMarkers.ContainsStandaloneMv("song mv.mp4"));
        Assert.False(MusicTitleMarkers.ContainsStandaloneMv("mvp 发布会"));
        Assert.False(MusicTitleMarkers.ContainsStandaloneMv("mvn 教程"));
        Assert.False(MusicTitleMarkers.ContainsStandaloneMv("2mv"));
        Assert.False(MusicTitleMarkers.ContainsStandaloneMv("m"));
    }

    [Fact]
    public void TimingDetectorPrefersMusicVideoOverAnimeMarker()
    {
        Assert.Equal(SubtitleTimingProfile.JapaneseLyrics, SubtitleTimingProfileDetector.Detect(ReproTitle + ".mp4", [], "ja"));
        Assert.Equal(SubtitleTimingProfile.JapaneseLyrics, SubtitleTimingProfileDetector.Detect("TVアニメ 主題歌.mp4", [], "ja"));
        Assert.Equal(SubtitleTimingProfile.Lyrics, SubtitleTimingProfileDetector.Detect("周杰伦 晴天 官方MV.mp4", [], "zh"));
        // 只有アニメ、没有音乐标记：仍是动漫档。
        Assert.Equal(SubtitleTimingProfile.Anime, SubtitleTimingProfileDetector.Detect("TVアニメ『ヤニねこ』 声優インタビュー.mp4", [], "ja"));
        Assert.Equal(SubtitleTimingProfile.Anime, SubtitleTimingProfileDetector.Detect("アニメ OP.mp4", []));
    }

    [Fact]
    public void MusicTitleMarkersMatchCrossPlatformFixture()
    {
        using var doc = LoadFixture();
        var markers = doc.RootElement.GetProperty("musicTitleMarkers").GetProperty("markers")
            .EnumerateArray().Select(item => item.GetString()!).ToArray();
        Assert.Equal(markers, MusicTitleMarkers.Markers);
    }

    // ── VAD 安全网（纯函数） ──

    private static AsrRecognizedContentStats Stats(double span, int words, int distinct, params string[] issues) => new()
    {
        SpeechSpanSeconds = span,
        WordCount = words,
        DistinctSegmentTextCount = distinct,
        QualityIssues = issues,
    };

    [Fact]
    public void RetryDecisionFiresOnReproNumbers()
    {
        // 实测：178 s，开 VAD 1 段 0.86 s、3 token。
        Assert.True(AsrVadFallbackPolicy.ShouldRetryWithoutVad(178, Stats(0.86, 3, 1)));
    }

    [Fact]
    public void RetryDecisionDoesNotFireForSpeech()
    {
        Assert.False(AsrVadFallbackPolicy.ShouldRetryWithoutVad(60, Stats(59.8, 182, 13)));   // 英文访谈 60 s 实测
        Assert.False(AsrVadFallbackPolicy.ShouldRetryWithoutVad(600, Stats(90, 150, 20)));    // 稀疏说话：15 token/分钟
        Assert.False(AsrVadFallbackPolicy.ShouldRetryWithoutVad(29, Stats(0, 0, 0)));         // 30 s 以下短片
        Assert.False(AsrVadFallbackPolicy.ShouldRetryWithoutVad(180, Stats(20, 200, 10)));    // 覆盖低但内容密
    }

    [Fact]
    public void AcceptDecisionTakesReproVadOffResult()
    {
        // 实测关 VAD：20 段、覆盖 139.9 s、268 token、无质量问题。
        Assert.True(AsrVadFallbackPolicy.ShouldAcceptVadOffResult(178, Stats(0.86, 3, 1), Stats(139.9, 268, 20)));
    }

    [Fact]
    public void AcceptDecisionRejectsHallucinationOnQuietVideo()
    {
        var vad = Stats(0, 0, 0);
        Assert.False(AsrVadFallbackPolicy.ShouldAcceptVadOffResult(178, vad, Stats(170, 60, 1, "phraseLoop")));
        Assert.False(AsrVadFallbackPolicy.ShouldAcceptVadOffResult(60, vad, Stats(58, 16, 1)));
        Assert.False(AsrVadFallbackPolicy.ShouldAcceptVadOffResult(178, vad, Stats(150, 300, 20, "scriptMismatch")));
        Assert.False(AsrVadFallbackPolicy.ShouldAcceptVadOffResult(178, vad, Stats(20, 300, 20)));
    }

    [Fact]
    public void AcceptDecisionDoesNotRejectOnLowConfidenceAlone()
    {
        Assert.True(AsrVadFallbackPolicy.ShouldAcceptVadOffResult(
            178, Stats(0.86, 3, 1), Stats(140, 268, 20, "stretchedLowConfidenceCJKToken")));
    }

    [Fact]
    public void ContentStatsMergeOverlappingSegments()
    {
        var transcript = MakeTranscript("t", [("一", 0, 2), ("二", 1, 3), ("一", 10, 12)], 2);
        var stats = AsrRecognizedContentStats.From(transcript, []);
        Assert.Equal(5, stats.SpeechSpanSeconds, 9);
        Assert.Equal(6, stats.WordCount);
        Assert.Equal(2, stats.DistinctSegmentTextCount);
    }

    [Fact]
    public void VadFallbackConstantsMatchCrossPlatformFixture()
    {
        using var doc = LoadFixture();
        var section = doc.RootElement.GetProperty("vadFallback");
        Assert.Equal(AsrVadFallbackPolicy.MinimumAudioSeconds, section.GetProperty("minimumAudioSeconds").GetDouble());
        Assert.Equal(AsrVadFallbackPolicy.LostAudioCoverageCeiling, section.GetProperty("lostAudioCoverageCeiling").GetDouble());
        Assert.Equal(AsrVadFallbackPolicy.LostAudioWordsPerMinuteCeiling, section.GetProperty("lostAudioWordsPerMinuteCeiling").GetDouble());
        Assert.Equal(AsrVadFallbackPolicy.MinimumCoverageGain, section.GetProperty("minimumCoverageGain").GetDouble());
        Assert.Equal(AsrVadFallbackPolicy.MinimumWordGainFactor, section.GetProperty("minimumWordGainFactor").GetDouble());
        Assert.Equal(AsrVadFallbackPolicy.MinimumAdditionalWords, section.GetProperty("minimumAdditionalWords").GetInt32());
        Assert.Equal(AsrVadFallbackPolicy.MinimumDistinctSegments, section.GetProperty("minimumDistinctSegments").GetInt32());
        var issues = section.GetProperty("hallucinationIssues").EnumerateArray().Select(item => item.GetString()!).ToHashSet();
        Assert.True(issues.SetEquals(AsrVadFallbackPolicy.HallucinationIssues));
    }

    // ── WAV 时长 ──

    [Fact]
    public void WavDurationReadsHeader()
    {
        var directory = MakeTemporaryDirectory();
        try
        {
            var path = Path.Combine(directory, "a.wav");
            WriteWav(path, 178, 100);
            Assert.Equal(178, AsrWavInfo.DurationSeconds(path)!.Value, 9);
            var notWav = Path.Combine(directory, "b.wav");
            File.WriteAllText(notWav, "wav fixture");
            Assert.Null(AsrWavInfo.DurationSeconds(notWav));
            Assert.Null(AsrWavInfo.DurationSeconds(Path.Combine(directory, "missing.wav")));
        }
        finally
        {
            Directory.Delete(directory, recursive: true);
        }
    }

    // ── 生成器接线 ──

    [Fact]
    public async Task GeneratorRetriesWithoutVadWhenSongIsLostAndUsesRicherResult()
    {
        using var env = new GeneratorEnvironment();
        var recognizer = new VadAwareRecognizer(LostSong(), RichSong());
        var output = await env.Generator(recognizer).GenerateSourceSubtitleAsync(env.Video, "ja", null, _ => { });
        var cues = SrtTools.ParseSrt(File.ReadAllText(output.Url));

        Assert.True(cues.Count > 10);
        Assert.Equal([true, false], recognizer.Requests.Select(request => request.VadEnabled).ToArray());
        Assert.All(recognizer.Requests, request => Assert.Equal(AsrRecognitionProfile.Speech, request.RecognitionProfile));
        Assert.Equal(["ja", "ja"], recognizer.Requests.Select(request => request.LanguageCode ?? "").ToArray());
        Assert.NotEqual(recognizer.Requests[0].CacheKey, recognizer.Requests[1].CacheKey);
        Assert.False(output.Confidence?.IsLowQuality);
    }

    [Fact]
    public async Task GeneratorFallbackRecordsUsedAndRejectedDiagnostics()
    {
        using var env = new GeneratorEnvironment();
        var lost = LostSong();
        var request = new AsrRequest
        {
            AudioPath = env.AudioPath,
            LanguageCode = "ja",
            ModelId = "whisper.cpp:test",
            VadEnabled = true,
            VadModelPath = env.VadModel,
            CacheKey = "vad-on",
        };
        WriteWav(env.AudioPath, 178, 100);

        var used = await env.Generator(new VadAwareRecognizer(lost, RichSong()))
            .VadFallbackIfNeededAsync(lost, lost.QualitySummary!.Value, request, env.Video, env.AudioPath, null, _ => { }, null, default);
        Assert.Equal("used", used!.Value.Transcript.BackendDiagnostics["vadFallback"]);
        Assert.False(used.Value.Request.VadEnabled);

        var rejected = await env.Generator(new VadAwareRecognizer(lost, LoopedHallucination()))
            .VadFallbackIfNeededAsync(lost, lost.QualitySummary!.Value, request, env.Video, env.AudioPath, null, _ => { }, null, default);
        Assert.Equal("rejected", rejected!.Value.Transcript.BackendDiagnostics["vadFallback"]);
        Assert.Equal("vad", rejected.Value.Transcript.Id);
        Assert.True(rejected.Value.Request.VadEnabled);
    }

    [Fact]
    public async Task GeneratorKeepsVadResultWhenVadOffOutputIsHallucinated()
    {
        using var env = new GeneratorEnvironment();
        var recognizer = new VadAwareRecognizer(LostSong(), LoopedHallucination());
        var output = await env.Generator(recognizer).GenerateSourceSubtitleAsync(env.Video, "ja", null, _ => { });
        var cues = SrtTools.ParseSrt(File.ReadAllText(output.Url));

        Assert.Equal([true, false], recognizer.Requests.Select(request => request.VadEnabled).ToArray());
        // 保留开 VAD 的那一句（关 VAD 的循环幻觉有 12 句）。
        Assert.Single(cues);
    }

    [Fact]
    public async Task GeneratorDoesNotRetryForNormalSpeech()
    {
        using var env = new GeneratorEnvironment(seconds: 60);
        var speech = MakeTranscript(
            "speech",
            Enumerable.Range(0, 13).Select(index => ($"これは{index}番目の文です", index * 4.6, index * 4.6 + 4.6)).ToList(),
            14);
        var recognizer = new VadAwareRecognizer(speech, RichSong());
        await env.Generator(recognizer).GenerateSourceSubtitleAsync(env.Video, "ja", null, _ => { });

        Assert.Equal([true], recognizer.Requests.Select(request => request.VadEnabled).ToArray());
    }

    [Fact]
    public async Task GeneratorDoesNotRetryWithoutVadModel()
    {
        using var env = new GeneratorEnvironment();
        File.Delete(env.VadModel);
        var recognizer = new VadAwareRecognizer(LostSong(), RichSong());
        await env.Generator(recognizer).GenerateSourceSubtitleAsync(env.Video, "ja", null, _ => { });

        Assert.Single(recognizer.Requests);
    }

    [Fact]
    public async Task GeneratorUsesLyricsProfileForMusicVideoTitleWithoutRetry()
    {
        using var env = new GeneratorEnvironment(videoName: ReproTitle + ".mp4");
        var recognizer = new VadAwareRecognizer(LostSong(), RichSong());
        await env.Generator(recognizer).GenerateSourceSubtitleAsync(env.Video, "ja", null, _ => { });

        Assert.Equal([false], recognizer.Requests.Select(request => request.VadEnabled).ToArray());
        Assert.Equal(AsrRecognitionProfile.LyricsHighQuality, recognizer.Requests[0].RecognitionProfile);
    }

    [Fact]
    public async Task GeneratorFallbackPropagatesCancellation()
    {
        using var env = new GeneratorEnvironment();
        var control = new TaskControlToken();
        var recognizer = new VadAwareRecognizer(LostSong(), RichSong(), onVadOff: control.Cancel);
        var error = await Assert.ThrowsAsync<MoongateException>(() =>
            env.Generator(recognizer).GenerateSourceSubtitleAsync(env.Video, "ja", control, _ => { }));
        Assert.Equal(MoongateErrorKind.Cancelled, error.Kind);
        Assert.Equal([true, false], recognizer.Requests.Select(request => request.VadEnabled).ToArray());
    }

    [Fact]
    public async Task GeneratorKeepsVadResultWhenVadOffPassFails()
    {
        using var env = new GeneratorEnvironment();
        var recognizer = new VadAwareRecognizer(LostSong(), RichSong(), vadOffError: ProcessFailed());
        var output = await env.Generator(recognizer).GenerateSourceSubtitleAsync(env.Video, "ja", null, _ => { });

        Assert.Equal([true, false], recognizer.Requests.Select(request => request.VadEnabled).ToArray());
        Assert.Single(SrtTools.ParseSrt(File.ReadAllText(output.Url)));
        Assert.Equal("failed", output.VadFallback);
    }

    [Fact]
    public async Task GeneratorReportsVadFallbackOutcomeOnResult()
    {
        using var env = new GeneratorEnvironment();
        var used = await env.Generator(new VadAwareRecognizer(LostSong(), RichSong()))
            .GenerateSourceSubtitleAsync(env.Video, "ja", null, _ => { });
        Assert.Equal("used", used.VadFallback);

        using var speechEnv = new GeneratorEnvironment(seconds: 60);
        var untouched = await speechEnv.Generator(new VadAwareRecognizer(Speech(), RichSong()))
            .GenerateSourceSubtitleAsync(speechEnv.Video, "ja", null, _ => { });
        Assert.Null(untouched.VadFallback);
    }

    // ── VAD 什么都没留下（空转写）──

    [Fact]
    public async Task GeneratorRescuesEmptyVadResultWithVadOffPass()
    {
        using var env = new GeneratorEnvironment();
        var recognizer = new VadAwareRecognizer(LostSong(), RichSong(), vadOnError: EmptyTranscript());
        var output = await env.Generator(recognizer).GenerateSourceSubtitleAsync(env.Video, "ja", null, _ => { });

        Assert.Equal([true, false], recognizer.Requests.Select(request => request.VadEnabled).ToArray());
        Assert.True(SrtTools.ParseSrt(File.ReadAllText(output.Url)).Count > 10);
        Assert.Equal("used", output.VadFallback);
    }

    [Fact]
    public async Task GeneratorRethrowsEmptyTranscriptWhenVadOffPassIsHallucinated()
    {
        using var env = new GeneratorEnvironment();
        var recognizer = new VadAwareRecognizer(LostSong(), LoopedHallucination(), vadOnError: EmptyTranscript());
        await AssertThrowsEmptyTranscript(() => env.Generator(recognizer).GenerateSourceSubtitleAsync(env.Video, "ja", null, _ => { }));
        Assert.Equal([true, false], recognizer.Requests.Select(request => request.VadEnabled).ToArray());
    }

    [Fact]
    public async Task GeneratorRethrowsEmptyTranscriptWhenVadOffPassFails()
    {
        using var env = new GeneratorEnvironment();
        var recognizer = new VadAwareRecognizer(LostSong(), RichSong(), vadOnError: EmptyTranscript(), vadOffError: ProcessFailed());
        await AssertThrowsEmptyTranscript(() => env.Generator(recognizer).GenerateSourceSubtitleAsync(env.Video, "ja", null, _ => { }));
        Assert.Equal([true, false], recognizer.Requests.Select(request => request.VadEnabled).ToArray());
    }

    [Fact]
    public async Task GeneratorDoesNotRetryEmptyVadResultOnShortClipOrWithoutVadModel()
    {
        using var shortEnv = new GeneratorEnvironment(seconds: 20);
        var shortRecognizer = new VadAwareRecognizer(LostSong(), RichSong(), vadOnError: EmptyTranscript());
        await AssertThrowsEmptyTranscript(() => shortEnv.Generator(shortRecognizer).GenerateSourceSubtitleAsync(shortEnv.Video, "ja", null, _ => { }));
        Assert.Equal([true], shortRecognizer.Requests.Select(request => request.VadEnabled).ToArray());

        using var noVadEnv = new GeneratorEnvironment();
        File.Delete(noVadEnv.VadModel);
        var noVadRecognizer = new VadAwareRecognizer(LostSong(), RichSong(), vadOnError: EmptyTranscript());
        await AssertThrowsEmptyTranscript(() => noVadEnv.Generator(noVadRecognizer).GenerateSourceSubtitleAsync(noVadEnv.Video, "ja", null, _ => { }));
        Assert.Single(noVadRecognizer.Requests);
    }

    // ── 缓存：重跑同一视频两遍都命中缓存；真解析器的空转写也被接住 ──

    [Fact]
    public async Task RerunHitsTranscriptCacheForBothPasses()
    {
        using var env = new GeneratorEnvironment();
        var runner = new VadSwitchingCommandRunner();
        var recognizer = env.WhisperRecognizer(runner);

        var first = await env.Generator(recognizer).GenerateSourceSubtitleAsync(env.Video, "ja", null, _ => { });
        Assert.Equal("used", first.VadFallback);
        Assert.Equal([true, false], runner.VadFlags);

        var second = await env.Generator(recognizer).GenerateSourceSubtitleAsync(env.Video, "ja", null, _ => { });
        Assert.Equal("used", second.VadFallback);
        Assert.Equal([true, false], runner.VadFlags);
        Assert.Equal(File.ReadAllText(first.Url), File.ReadAllText(second.Url));
    }

    [Fact]
    public async Task RealParserEmptyVadOutputIsRescued()
    {
        using var env = new GeneratorEnvironment();
        var runner = new VadSwitchingCommandRunner(emptyWhenVad: true);
        var output = await env.Generator(env.WhisperRecognizer(runner)).GenerateSourceSubtitleAsync(env.Video, "ja", null, _ => { });

        Assert.Equal([true, false], runner.VadFlags);
        Assert.Equal("used", output.VadFallback);
        Assert.True(SrtTools.ParseSrt(File.ReadAllText(output.Url)).Count > 10);
    }

    [Fact]
    public void WavDurationIgnoresOversizedChunkInsteadOfThrowing()
    {
        var directory = MakeTemporaryDirectory();
        try
        {
            var path = Path.Combine(directory, "bad.wav");
            using (var stream = new MemoryStream())
            using (var writer = new BinaryWriter(stream, Encoding.ASCII, leaveOpen: true))
            {
                writer.Write(Encoding.ASCII.GetBytes("RIFF")); writer.Write(100u); writer.Write(Encoding.ASCII.GetBytes("WAVE"));
                writer.Write(Encoding.ASCII.GetBytes("LIST")); writer.Write(0x9000_0000u);
                writer.Write(new byte[32]);
                writer.Flush();
                File.WriteAllBytes(path, stream.ToArray());
            }
            Assert.Null(AsrWavInfo.DurationSeconds(path));
        }
        finally
        {
            Directory.Delete(directory, recursive: true);
        }
    }

    private static async Task AssertThrowsEmptyTranscript(Func<Task> body)
    {
        var error = await Assert.ThrowsAsync<WhisperCppRecognizerException>(body);
        Assert.Equal(WhisperCppRecognizerError.EmptyTranscript, error.Reason);
    }

    private static WhisperCppRecognizerException EmptyTranscript() => new(WhisperCppRecognizerError.EmptyTranscript);

    private static WhisperCppRecognizerException ProcessFailed() =>
        new(WhisperCppRecognizerError.ProcessFailed, status: 1, stderrTail: "boom");

    private static AsrTranscript Speech() => MakeTranscript(
        "speech",
        Enumerable.Range(0, 13).Select(index => ($"これは{index}番目の文です", index * 4.6, index * 4.6 + 4.6)).ToList(),
        14);

    // ── Helpers ──

    private static AsrTranscript LostSong() => MakeTranscript("vad", [("何もない", 1.12, 1.98)], 3);

    private static AsrTranscript RichSong() => MakeTranscript(
        "vad-off",
        Enumerable.Range(0, 20).Select(index => ($"歌詞の{index}行目 終わってる", 1 + index * 7.0, 1 + index * 7.0 + 6.5)).ToList(),
        13);

    private static AsrTranscript LoopedHallucination() => MakeTranscript(
        "vad-off-loop",
        Enumerable.Range(0, 12).Select(index => ("ご視聴ありがとうございました", index * 14.8, index * 14.8 + 14)).ToList(),
        5);

    private static AsrTranscript MakeTranscript(string id, IReadOnlyList<(string Text, double Start, double End)> segments, int wordsPerSegment)
    {
        var words = new List<AsrWord>();
        for (var segmentIndex = 0; segmentIndex < segments.Count; segmentIndex++)
        {
            var (_, start, end) = segments[segmentIndex];
            var step = (end - start) / wordsPerSegment;
            for (var index = 0; index < wordsPerSegment; index++)
            {
                words.Add(new AsrWord
                {
                    Text = "語" + (segmentIndex * 100 + index),
                    StartSeconds = start + index * step,
                    EndSeconds = start + (index + 1) * step,
                    Probability = 0.9,
                });
            }
        }
        var asrSegments = segments.Select(segment => new AsrSegment
        {
            Text = segment.Text,
            StartSeconds = segment.Start,
            EndSeconds = segment.End,
        }).ToList();
        return new AsrTranscript
        {
            Id = id,
            LanguageCode = "ja",
            DurationSeconds = segments.Max(segment => segment.End),
            Words = words,
            SourceModelId = "whisper.cpp:test",
            Segments = asrSegments,
            QualitySummary = LocalAsrConfidence.Assess(words, "ja", asrSegments, "ja"),
        };
    }

    private static JsonDocument LoadFixture()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null && !File.Exists(Path.Combine(dir.FullName, "Package.swift")))
        {
            dir = dir.Parent;
        }
        Assert.NotNull(dir);
        var path = Path.Combine(dir!.FullName, "Tests", "fixtures", "whisper-timing-constants.json");
        return JsonDocument.Parse(File.ReadAllText(path));
    }

    private static string MakeTemporaryDirectory()
    {
        var path = Path.Combine(Path.GetTempPath(), "moongate-vad-fallback-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(path);
        return path;
    }

    /// <summary>写一个只有头和静音数据的 PCM WAV；byteRate 故意很小，避免测试写几 MB 文件。</summary>
    private static void WriteWav(string path, double seconds, uint byteRate)
    {
        var dataSize = (uint)(seconds * byteRate);
        using var stream = new MemoryStream();
        using (var writer = new BinaryWriter(stream, Encoding.ASCII, leaveOpen: true))
        {
            writer.Write(Encoding.ASCII.GetBytes("RIFF")); writer.Write(36 + dataSize); writer.Write(Encoding.ASCII.GetBytes("WAVE"));
            writer.Write(Encoding.ASCII.GetBytes("fmt ")); writer.Write(16u); writer.Write((ushort)1); writer.Write((ushort)1);
            writer.Write(byteRate / 2); writer.Write(byteRate); writer.Write((ushort)2); writer.Write((ushort)16);
            writer.Write(Encoding.ASCII.GetBytes("data")); writer.Write(dataSize);
            writer.Write(new byte[dataSize]);
        }
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllBytes(path, stream.ToArray());
    }

    private sealed class GeneratorEnvironment : IDisposable
    {
        public string Directory { get; } = MakeTemporaryDirectory();
        public string Video { get; }
        public string Ffmpeg { get; }
        public string VadModel { get; }
        public double Seconds { get; }
        public string WorkDirectory => Path.Combine(Directory, "work");
        public string AudioPath => Path.Combine(Directory, "direct.wav");

        public GeneratorEnvironment(double seconds = 178, string videoName = "clip.mp4")
        {
            Seconds = seconds;
            Video = Path.Combine(Directory, videoName);
            Ffmpeg = Path.Combine(Directory, OperatingSystem.IsWindows() ? "ffmpeg.exe" : "ffmpeg");
            VadModel = Path.Combine(Directory, "ggml-silero.bin");
            File.WriteAllText(Video, "video fixture");
            File.WriteAllText(Ffmpeg, "#!/bin/sh\n");
            File.WriteAllText(VadModel, "vad fixture");
        }

        public WhisperCppLocalAsrSubtitleGenerator Generator(ISpeechRecognizer recognizer) => new(
            Ffmpeg,
            WorkDirectory,
            recognizer,
            modelId: "whisper.cpp:test",
            vadModelPath: VadModel,
            audioActivityDetector: new FailingAudioActivityDetector(),
            audioExtractor: new WavWritingExtractor(Seconds));

        /// <summary>真实 WhisperCppSpeechRecognizer（真解析器 + 真转写缓存），whisper-cli 进程由 runner 假装。</summary>
        public WhisperCppSpeechRecognizer WhisperRecognizer(IAsrCommandRunner runner)
        {
            var runtime = Path.Combine(Directory, OperatingSystem.IsWindows() ? "whisper-cli.exe" : "whisper-cli");
            var model = Path.Combine(Directory, "ggml-test.bin");
            File.WriteAllText(runtime, "#!/bin/sh\n");
            if (!OperatingSystem.IsWindows())
            {
                File.SetUnixFileMode(runtime, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            }
            File.WriteAllText(model, "model fixture");
            return new WhisperCppSpeechRecognizer(
                new AsrRuntimeInfo { ExecutablePath = runtime },
                model,
                Path.Combine(Directory, "out"),
                new AsrTranscriptCacheStore(Path.Combine(Directory, "cache")),
                runner);
        }

        public void Dispose()
        {
            if (System.IO.Directory.Exists(Directory)) System.IO.Directory.Delete(Directory, recursive: true);
        }
    }

    private sealed class WavWritingExtractor(double seconds) : IAsrAudioExtractor
    {
        public Task<string> ExtractAudioAsync(
            AsrAudioExtractionPlan plan,
            TaskControlToken? control,
            Action<AsrProgress> progress,
            CancellationToken ct = default)
        {
            WriteWav(plan.OutputPath, seconds, 100);
            return Task.FromResult(plan.OutputPath);
        }
    }

    private sealed class FailingAudioActivityDetector : IAsrAudioActivityDetector
    {
        public Task<AsrAudioActivity> DetectActivityAsync(
            string audioPath,
            string ffmpegPath,
            TaskControlToken? control,
            CancellationToken ct = default) =>
            throw new InvalidOperationException("unavailable");
    }

    private sealed class VadAwareRecognizer(
        AsrTranscript vadOn,
        AsrTranscript vadOff,
        Action? onVadOff = null,
        Exception? vadOnError = null,
        Exception? vadOffError = null) : ISpeechRecognizer
    {
        private readonly object _lock = new();
        private readonly List<AsrRequest> _requests = [];

        public IReadOnlyList<AsrRequest> Requests
        {
            get { lock (_lock) return [.. _requests]; }
        }

        public Task<AsrReadiness> ReadinessAsync(AsrRequest request, CancellationToken ct = default) =>
            Task.FromResult(new AsrReadiness { Status = AsrReadinessStatus.Ready, ModelId = request.ModelId, Message = "ready" });

        public async Task<AsrTranscript> TranscribeAsync(
            AsrRequest request,
            Action<AsrProgress> progress,
            TaskControlToken? control = null,
            CancellationToken ct = default)
        {
            lock (_lock) _requests.Add(request);
            if (!request.VadEnabled && onVadOff is not null)
            {
                onVadOff();
                if (control is not null) await control.GateAsync(ct);
            }
            if ((request.VadEnabled ? vadOnError : vadOffError) is { } error) throw error;
            return request.VadEnabled ? vadOn : vadOff;
        }
    }

    /// <summary>
    /// 真实 WhisperCppSpeechRecognizer 用的假 whisper-cli：开 VAD 只吐 1 句（或 emptyWhenVad 时空转写），关 VAD 吐 20 句不同的歌词，
    /// 并记录每次真正「跑进程」时的 VAD 开关（命中缓存时不会被调用）。镜像 Swift VADSwitchingCommandRunner。
    /// </summary>
    private sealed class VadSwitchingCommandRunner(bool emptyWhenVad = false) : IAsrCommandRunner
    {
        private const string Kana = "あいうえおかきくけこさしすせそたちつてとなにぬねのはひふへほまみむめもやゆよらりるれろわをん";
        private readonly object _lock = new();
        private readonly List<bool> _flags = [];

        public bool[] VadFlags
        {
            get { lock (_lock) return [.. _flags]; }
        }

        public Task<AsrCommandResult> RunWhisperAsync(
            WhisperCppCommandPlan plan,
            TaskControlToken? control,
            Action<string> onLine,
            CancellationToken ct = default)
        {
            lock (_lock) _flags.Add(plan.Request.VadEnabled);
            List<object> segments;
            if (plan.Request.VadEnabled)
            {
                segments = emptyWhenVad ? [] : [Segment(["何もない"], 1120, 1980)];
            }
            else
            {
                segments = Enumerable.Range(0, 20).Select(index =>
                {
                    var words = Enumerable.Range(0, 13)
                        .Select(word => $"{Kana[(index * 13 + word) % Kana.Length]}{Kana[(index * 7 + word * 3) % Kana.Length]}")
                        .ToList();
                    var start = 1000 + index * 7000;
                    return Segment(words, start, start + 6500);
                }).ToList();
            }
            System.IO.Directory.CreateDirectory(Path.GetDirectoryName(plan.OutputJsonPath)!);
            File.WriteAllText(plan.OutputJsonPath, JsonSerializer.Serialize(new Dictionary<string, object>
            {
                ["result"] = new Dictionary<string, object> { ["language"] = "ja" },
                ["transcription"] = segments,
            }));
            return Task.FromResult(new AsrCommandResult { Status = 0, StderrTail = "" });
        }

        private static object Segment(IReadOnlyList<string> words, int startMs, int endMs)
        {
            var step = (endMs - startMs) / Math.Max(words.Count, 1);
            return new Dictionary<string, object>
            {
                ["text"] = " " + string.Join(" ", words),
                ["offsets"] = new Dictionary<string, int> { ["from"] = startMs, ["to"] = endMs },
                ["tokens"] = words.Select((word, index) => new Dictionary<string, object>
                {
                    ["text"] = " " + word,
                    ["offsets"] = new Dictionary<string, int> { ["from"] = startMs + index * step, ["to"] = startMs + (index + 1) * step },
                }).ToList(),
            };
        }
    }
}
