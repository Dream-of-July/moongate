using System.Text;
using Moongate.Core;

namespace MoongateCore.Tests;

/// <summary>Mirror of Swift WhisperVADClockTests. All data is synthetic.</summary>
public class WhisperVadClockTests
{
    private static readonly WhisperVadTimeline.SpeechSegment[] ThreeSegments =
    [
        new(1.00, 2.50),
        new(4.00, 5.20),
        new(9.00, 9.80),
    ];

    internal const string ShortenedClockJson = """
    {
      "result": { "language": "en" },
      "transcription": [
        { "text": " alpha beta", "offsets": { "from": 1000, "to": 2500 },
          "tokens": [
            { "text": " alpha", "offsets": { "from": 0, "to": 700 }, "t_dtw": 5 },
            { "text": " beta", "offsets": { "from": 700, "to": 1500 }, "t_dtw": 75 }
          ] },
        { "text": " gamma delta", "offsets": { "from": 4000, "to": 5200 },
          "tokens": [
            { "text": " gamma", "offsets": { "from": 1700, "to": 2300 }, "t_dtw": 172 },
            { "text": " delta", "offsets": { "from": 2300, "to": 2900 }, "t_dtw": 232 }
          ] },
        { "text": " epsilon", "offsets": { "from": 9000, "to": 9800 },
          "tokens": [
            { "text": " epsilon", "offsets": { "from": 3100, "to": 3800 }, "t_dtw": 312 }
          ] }
      ]
    }
    """;

    private static AsrRequest VadRequest() => new()
    {
        AudioPath = "/tmp/a.wav",
        LanguageCode = "en",
        ModelId = "whisper.cpp:large-v3-turbo-q5_0",
        VadEnabled = true,
        WordTimestamps = true,
        DtwTokenTimestamps = true,
    };

    [Fact]
    public void TimelineRebuildsWhisperCppTable()
    {
        var timeline = new WhisperVadTimeline(ThreeSegments);
        Assert.Equal(3, timeline.Chunks.Count);
        Assert.Equal(0.00, timeline.Chunks[0].ProcessedStart, 9);
        Assert.Equal(1.60, timeline.Chunks[0].ProcessedEnd, 9);
        Assert.Equal(1.70, timeline.Chunks[1].ProcessedStart, 9);
        Assert.Equal(3.00, timeline.Chunks[1].ProcessedEnd, 9);
        Assert.Equal(3.10, timeline.Chunks[2].ProcessedStart, 9);
        Assert.Equal(3.90, timeline.Chunks[2].ProcessedEnd, 9);
        Assert.Equal(5.90, timeline.RemovedSeconds, 9);
    }

    [Fact]
    public void TimelineMapsInsideChunksOverlapAndInsertedSilence()
    {
        var timeline = new WhisperVadTimeline(ThreeSegments);
        Assert.Equal(1.75, timeline.OriginalSeconds(0.80, WhisperVadTimeline.Edge.Start), 9);
        Assert.Equal(9.40, timeline.OriginalSeconds(3.50, WhisperVadTimeline.Edge.Start), 9);
        Assert.Equal(1.0 + 1.55 / 1.60 * 1.5, timeline.OriginalSeconds(1.55, WhisperVadTimeline.Edge.End), 9);
        Assert.Equal(4.00, timeline.OriginalSeconds(1.65, WhisperVadTimeline.Edge.Start), 9);
        Assert.Equal(2.50, timeline.OriginalSeconds(1.65, WhisperVadTimeline.Edge.End), 9);
        Assert.Equal(9.90, timeline.OriginalSeconds(4.00, WhisperVadTimeline.Edge.End), 9);
        Assert.Equal(2.0, new WhisperVadTimeline([]).OriginalSeconds(2.0, WhisperVadTimeline.Edge.Start));
    }

    [Fact]
    public void SpanEndPastItsStartChunkSnapsToThatChunksSpeechEnd()
    {
        var timeline = new WhisperVadTimeline(ThreeSegments);
        Assert.Equal(5.20, timeline.OriginalEndSeconds(3.15, 2.80), 9);
        Assert.Equal(9.05, timeline.OriginalSeconds(3.15, WhisperVadTimeline.Edge.End), 9);
        Assert.Equal(timeline.OriginalSeconds(2.90, WhisperVadTimeline.Edge.End), timeline.OriginalEndSeconds(2.90, 2.80), 9);
        Assert.Equal(9.40, timeline.OriginalEndSeconds(3.50, 3.20), 9);
        Assert.Equal(1, timeline.ChunkIndex(1.65));
        Assert.Equal(timeline.OriginalSeconds(2.00, WhisperVadTimeline.Edge.End), timeline.OriginalEndSeconds(2.00, 1.65), 9);
        Assert.Null(new WhisperVadTimeline([]).ChunkIndex(1));
    }

    [Fact]
    public void ParserKeepsTheLastWordBeforeAPauseOutOfThePause()
    {
        const string json = """
        {
          "result": { "language": "en" },
          "transcription": [
            { "text": " alpha", "offsets": { "from": 1000, "to": 2500 },
              "tokens": [ { "text": " alpha", "offsets": { "from": 0, "to": 1500 } } ] },
            { "text": " gamma delta epsilon", "offsets": { "from": 4000, "to": 9800 },
              "tokens": [
                { "text": " gamma", "offsets": { "from": 1700, "to": 2300 } },
                { "text": " delta", "offsets": { "from": 2300, "to": 3150 } },
                { "text": " epsilon", "offsets": { "from": 3150, "to": 3800 } }
              ] }
          ]
        }
        """;
        var transcript = new WhisperCppJsonTranscriptParser().Parse(
            Encoding.UTF8.GetBytes(json), VadRequest(), "vad", vadTimeline: new WhisperVadTimeline(ThreeSegments));
        Assert.Equal(["alpha", "gamma", "delta", "epsilon"], transcript.Words.Select(word => word.Text).ToArray());
        Assert.Equal(5.20, transcript.Words[2].EndSeconds, 6);
        Assert.True(transcript.Words[3].StartSeconds - transcript.Words[2].EndSeconds > 3.5);
    }

    [Fact]
    public void TimelineRoundsToCentiseconds()
    {
        var timeline = new WhisperVadTimeline([new(1.004, 2.496), new(4.0, 5.0)]);
        Assert.Equal(1.00, timeline.Chunks[0].OriginalStart, 9);
        Assert.Equal(2.50, timeline.Chunks[0].OriginalEnd, 9);
    }

    [Fact]
    public void SpeechSegmentsFromLogIgnoreOtherLinesBadNumbersAndSortLater()
    {
        string[] lines =
        [
            "whisper_init_from_file: loading model",
            "whisper_vad_segments_from_probs: VAD segment 1: start = 4.00, end = 5.20 (duration: 1.20)",
            "whisper_vad_segments_from_probs: VAD segment 0: start = 1.00, end = 2.50 (duration: 1.50)",
            "whisper_vad_segments_from_probs: VAD segment 2: start = x.y, end = 9.80 (duration: 0.80)",
            "whisper_vad_segments_from_probs: VAD segment 3: start = 9.00, end = 8.00",
            "whisper_vad_segments_from_probs: VAD segment 4: start = 9.00, end = 9.80 (duration: 0.80)",
            "progress = 50%",
        ];
        var segments = WhisperVadTimeline.SpeechSegmentsFromLog(lines);
        Assert.Equal([4.00, 1.00, 9.00], segments.Select(segment => segment.StartSeconds).ToArray());
        Assert.Equal(new WhisperVadTimeline(ThreeSegments).Chunks, new WhisperVadTimeline(segments).Chunks);
    }

    [Fact]
    public void ClockCheckVerdicts()
    {
        var timeline = new WhisperVadTimeline(ThreeSegments);
        WhisperVadClockCheck.Anchor[] shortened = [new(1.00, 0.00), new(4.00, 1.70), new(9.00, 3.10)];
        Assert.Equal(WhisperVadClockCheck.Verdict.Remap, WhisperVadClockCheck.Decide(shortened, timeline));
        WhisperVadClockCheck.Anchor[] original = [new(1.00, 1.02), new(4.00, 4.05), new(9.00, 9.00)];
        Assert.Equal(WhisperVadClockCheck.Verdict.AlreadyOriginal, WhisperVadClockCheck.Decide(original, timeline));
        Assert.Equal(WhisperVadClockCheck.Verdict.Inconclusive, WhisperVadClockCheck.Decide([], timeline));
        Assert.Equal(WhisperVadClockCheck.Verdict.Inconclusive, WhisperVadClockCheck.Decide(shortened, new WhisperVadTimeline([])));
    }

    [Fact]
    public void ParserPutsWordTimesBackOnTheVideosClockBeforeDtw()
    {
        var transcript = new WhisperCppJsonTranscriptParser().Parse(
            Encoding.UTF8.GetBytes(ShortenedClockJson), VadRequest(), "vad", vadTimeline: new WhisperVadTimeline(ThreeSegments));
        Assert.Equal(["alpha", "beta", "gamma", "delta", "epsilon"], transcript.Words.Select(word => word.Text).ToArray());
        Assert.Equal(1.0 + 0.05 / 1.6 * 1.5, transcript.Words[0].StartSeconds, 6);
        Assert.Equal(4.0 + 0.02 / 1.3 * 1.2, transcript.Words[2].StartSeconds, 6);
        Assert.Equal(9.02, transcript.Words[4].StartSeconds, 6);
        Assert.True(transcript.Words[1].EndSeconds <= 2.5 + 1e-6);
        Assert.Equal("vadRemapped", transcript.BackendDiagnostics["wordClock"]);
        Assert.Equal("3", transcript.BackendDiagnostics["vadSpeechSegments"]);
        AssertClockConsistent(transcript);
    }

    [Fact]
    public void WithVadWordTimesAgreeWithSegmentTimes()
    {
        var timeline = new WhisperVadTimeline(WhisperVadTimeline.SpeechSegmentsFromLog(
        [
            "whisper_vad_segments_from_probs: VAD segment 0: start = 1.00, end = 2.50 (duration: 1.50)",
            "whisper_vad_segments_from_probs: VAD segment 1: start = 4.00, end = 5.20 (duration: 1.20)",
            "whisper_vad_segments_from_probs: VAD segment 2: start = 9.00, end = 9.80 (duration: 0.80)",
        ]));
        var transcript = new WhisperCppJsonTranscriptParser().Parse(
            Encoding.UTF8.GetBytes(ShortenedClockJson), VadRequest(), "vad", vadTimeline: timeline);
        AssertClockConsistent(transcript);
    }

    [Fact]
    public void ParserLeavesTokensAloneWhenTheyAlreadyAgree()
    {
        const string json = """
        {
          "result": { "language": "en" },
          "transcription": [
            { "text": " alpha", "offsets": { "from": 1000, "to": 2500 },
              "tokens": [ { "text": " alpha", "offsets": { "from": 1000, "to": 2400 } } ] },
            { "text": " gamma", "offsets": { "from": 4000, "to": 5200 },
              "tokens": [ { "text": " gamma", "offsets": { "from": 4000, "to": 5100 } } ] }
          ]
        }
        """;
        var transcript = new WhisperCppJsonTranscriptParser().Parse(
            Encoding.UTF8.GetBytes(json), VadRequest(), "vad", vadTimeline: new WhisperVadTimeline(ThreeSegments));
        Assert.Equal([1.0, 4.0], transcript.Words.Select(word => word.StartSeconds).ToArray());
        Assert.Equal("alreadyOriginal", transcript.BackendDiagnostics["wordClock"]);
    }

    [Fact]
    public void ParserWithoutTimelineIsUnchanged()
    {
        var parser = new WhisperCppJsonTranscriptParser();
        var date = DateTimeOffset.FromUnixTimeSeconds(1_800_000_000);
        var plain = parser.Parse(Encoding.UTF8.GetBytes(ShortenedClockJson), VadRequest(), "x", date);
        Assert.False(plain.BackendDiagnostics.ContainsKey("wordClock"));
        Assert.False(plain.BackendDiagnostics.ContainsKey("vadSpeechSegments"));
        Assert.Equal(0.05, plain.Words[0].StartSeconds, 9);
        var empty = parser.Parse(Encoding.UTF8.GetBytes(ShortenedClockJson), VadRequest(), "x", date, new WhisperVadTimeline([]));
        Assert.Equal(plain.Words, empty.Words);
        Assert.Equal("asDecoded", empty.BackendDiagnostics["wordClock"]);
        Assert.Equal("0", empty.BackendDiagnostics["vadSpeechSegments"]);
    }

    [Fact]
    public async Task RecognizerMapsWithTheLastAttemptsVadLines()
    {
        var directory = Path.Combine(Path.GetTempPath(), "moongate-vad-clock-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        try
        {
            var audio = Path.Combine(directory, "audio.wav");
            var model = Path.Combine(directory, "ggml-test.bin");
            var vadModel = Path.Combine(directory, "ggml-silero.bin");
            var runtime = Path.Combine(directory, OperatingSystem.IsWindows() ? "whisper-cli.exe" : "whisper-cli");
            File.WriteAllText(audio, "audio fixture");
            File.WriteAllText(model, "model fixture");
            File.WriteAllText(vadModel, "vad fixture");
            File.WriteAllText(runtime, "#!/bin/sh\n");
            if (!OperatingSystem.IsWindows())
            {
                File.SetUnixFileMode(runtime, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            }
            var calls = 0;
            var runner = new LineCommandRunner((plan, onLine) =>
            {
                Interlocked.Increment(ref calls);
                Assert.True(plan.UsesVad);
                if (!plan.Arguments.Contains("--no-gpu"))
                {
                    onLine("whisper_vad_segments_from_probs: VAD segment 0: start = 50.00, end = 60.00 (duration: 10.00)");
                    return new AsrCommandResult { Status = 1, StderrTail = "ggml_metal_buffer_init: error: failed to allocate buffer" };
                }
                onLine("whisper_vad_segments_from_probs: VAD segment 0: start = 1.00, end = 2.50 (duration: 1.50)");
                onLine("whisper_print_progress_callback: progress =  50%");
                onLine("whisper_vad_segments_from_probs: VAD segment 1: start = 4.00, end = 5.20 (duration: 1.20)");
                onLine("whisper_vad_segments_from_probs: VAD segment 2: start = 9.00, end = 9.80 (duration: 0.80)");
                Directory.CreateDirectory(Path.GetDirectoryName(plan.OutputJsonPath)!);
                File.WriteAllText(plan.OutputJsonPath, ShortenedClockJson);
                return new AsrCommandResult { Status = 0, StderrTail = "" };
            });
            var recognizer = new WhisperCppSpeechRecognizer(
                new AsrRuntimeInfo { ExecutablePath = runtime },
                model,
                Path.Combine(directory, "out"),
                commandRunner: runner);
            var transcript = await recognizer.TranscribeAsync(new AsrRequest
            {
                AudioPath = audio,
                LanguageCode = "en",
                ModelId = "whisper.cpp:test",
                VadEnabled = true,
                VadModelPath = vadModel,
                WordTimestamps = true,
            }, _ => { });
            Assert.Equal(2, calls);
            Assert.Equal("vadRemapped", transcript.BackendDiagnostics["wordClock"]);
            AssertClockConsistent(transcript);
        }
        finally
        {
            if (Directory.Exists(directory)) Directory.Delete(directory, recursive: true);
        }
    }

    [Fact]
    public void CacheKeySaltOnlyForRunsThatUsedVad()
    {
        var directory = Path.Combine(Path.GetTempPath(), "moongate-vad-salt-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        try
        {
            var vadModel = Path.Combine(directory, "ggml-silero.bin");
            Assert.Equal("", WhisperCppLocalAsrSubtitleGenerator.VadClockCacheSalt(false, null));
            Assert.Equal("", WhisperCppLocalAsrSubtitleGenerator.VadClockCacheSalt(true, vadModel));
            File.WriteAllText(vadModel, "vad fixture");
            Assert.Equal("", WhisperCppLocalAsrSubtitleGenerator.VadClockCacheSalt(false, vadModel));
            Assert.Equal("\nvadClock=original", WhisperCppLocalAsrSubtitleGenerator.VadClockCacheSalt(true, vadModel));
        }
        finally
        {
            if (Directory.Exists(directory)) Directory.Delete(directory, recursive: true);
        }
    }

    [Fact]
    public void VadClockConstantsMatchCrossPlatformFixture()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        while (directory is not null && !File.Exists(Path.Combine(directory.FullName, "Tests", "fixtures", "whisper-timing-constants.json")))
        {
            directory = directory.Parent;
        }
        Assert.NotNull(directory);
        using var document = System.Text.Json.JsonDocument.Parse(File.ReadAllText(
            Path.Combine(directory!.FullName, "Tests", "fixtures", "whisper-timing-constants.json")));
        var clock = document.RootElement.GetProperty("vadClock");
        Assert.Equal(WhisperVadTimeline.DefaultOverlapSeconds, clock.GetProperty("overlapSeconds").GetDouble());
        Assert.Equal(WhisperVadTimeline.InsertedSilenceSeconds, clock.GetProperty("insertedSilenceSeconds").GetDouble());
        Assert.Equal(WhisperVadClockCheck.AgreementToleranceSeconds, clock.GetProperty("agreementToleranceSeconds").GetDouble());
    }

    private static void AssertClockConsistent(AsrTranscript transcript)
    {
        var wordIndex = 0;
        foreach (var segment in transcript.Segments)
        {
            Assert.True(wordIndex >= transcript.Words.Count || transcript.Words[wordIndex].StartSeconds >= segment.StartSeconds - 0.25);
            if (wordIndex >= transcript.Words.Count) break;
            Assert.InRange(transcript.Words[wordIndex].StartSeconds, segment.StartSeconds - 0.25, segment.StartSeconds + 0.25);
            while (wordIndex < transcript.Words.Count && transcript.Words[wordIndex].StartSeconds <= segment.EndSeconds + 0.25)
            {
                wordIndex++;
            }
        }
    }

    private sealed class LineCommandRunner(Func<WhisperCppCommandPlan, Action<string>, AsrCommandResult> handler) : IAsrCommandRunner
    {
        public Task<AsrCommandResult> RunWhisperAsync(
            WhisperCppCommandPlan plan,
            TaskControlToken? control,
            Action<string> onLine,
            CancellationToken ct = default) => Task.FromResult(handler(plan, onLine));
    }
}
