using System.Text.Json;
using Moongate.Core;

namespace MoongateCore.Tests;

/// <summary>Mirror of Swift SpeechTimingAndPlannedProfileTests. Synthetic data only.</summary>
public class SpeechTimingAndPlannedProfileTests
{
    private static SubtitleCue Cue(int index, double start, double end, string text) =>
        new(index, SrtTools.SecondsToSrtTime(start), SrtTools.SecondsToSrtTime(end), text,
            [new SubtitleCueSourceFragment(start, end, text)]);

    [Fact]
    public void SpeechOnsetIsALittleEarlierButNeverBeforeThePreviousCueOrZero()
    {
        var cues = WhisperCueRetimer.Retime(
            [Cue(1, 1.00, 2.00, "first line"), Cue(2, 4.00, 5.00, "second line"), Cue(3, 5.50, 6.50, "third line")],
            20);
        var starts = cues.Select(c => SrtTools.SrtTimeToSeconds(c.Start)!.Value).ToArray();
        var ends = cues.Select(c => SrtTools.SrtTimeToSeconds(c.End)!.Value).ToArray();
        Assert.Equal(1.00, starts[0], 3);
        Assert.Equal(3.90, starts[1], 3);
        Assert.Equal(5.42, starts[2], 3);
        Assert.Equal(2.45, ends[0], 3);
        Assert.Equal(5.42, ends[1], 3);
        Assert.Equal(6.95, ends[2], 3);
        Assert.Equal("00:00:00,000", WhisperCueRetimer.Retime([Cue(1, 0.05, 1.0, "a b")], 5)[0].Start);
    }

    private static AsrTranscript BorderlineTalk()
    {
        var words = new List<AsrWord>();
        var t = 1.0;
        for (var i = 0; i < 24; i++)
        {
            words.Add(new AsrWord { Text = "alpha", StartSeconds = t, EndSeconds = t + 0.8, Probability = 0.95 });
            words.Add(new AsrWord { Text = "beta", StartSeconds = t + 0.8, EndSeconds = t + 1.6, Probability = 0.95 });
            words.Add(new AsrWord { Text = "gamma", StartSeconds = t + 1.6, EndSeconds = t + 2.47, Probability = 0.95 });
            t += 2.47 + 1.8;
        }
        return new AsrTranscript { Id = "borderline", LanguageCode = "en", DurationSeconds = t + 2, Words = words, SourceModelId = "whisper.cpp:test" };
    }

    [Fact]
    public void DetectionReadsTheFirstPassTimedTheWayItWasTuned()
    {
        var transcript = BorderlineTalk();
        var current = AsrTranscriptMapper.SourceCues(transcript, SubtitleTimingProfile.Speech);
        Assert.Equal(SubtitleTimingProfile.Lyrics, SubtitleTimingProfileDetector.Detect("talk.mp4", current, "en"));
        Assert.Equal(SubtitleTimingProfile.Speech, AsrTranscriptMapper.DetectedTimingProfile(transcript, "talk.mp4"));
        var planned = AsrTranscriptMapper.PlannedSourceCues(transcript, "talk.mp4");
        Assert.Equal(SubtitleTimingProfile.Speech, planned.Profile);
        Assert.Equal(current.Select(c => c.Start), planned.Cues.Select(c => c.Start));
    }

    [Fact]
    public void TranslationUsesTheProfileThisRunPlanned()
    {
        var directory = Path.Combine(Path.GetTempPath(), "moongate-planned-profile-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(directory);
        try
        {
            var subtitle = AsrTranscriptMapper.WriteLocalAsrSourceSrt(BorderlineTalk(), Path.Combine(directory, "talk.mp4"));
            var raw = File.ReadAllText(subtitle);
            Assert.Equal(SubtitleTimingProfile.Speech, LocalAsrPlannedProfiles.Find(raw));
            var cues = SrtTools.ParseSubtitle(raw, subtitle);
            var name = Path.GetFileName(subtitle);
            Assert.True(ConfiguredTranslator.LooksLikeLocalAsrLyrics(name, cues, null));
            Assert.False(ConfiguredTranslator.LooksLikeLocalAsrLyrics(name, cues, LocalAsrPlannedProfiles.Find(raw)));
            Assert.Null(LocalAsrPlannedProfiles.Find(raw + "\n"));
        }
        finally
        {
            Directory.Delete(directory, recursive: true);
        }
    }

    [Fact]
    public void DetectionConstantsMatchCrossPlatformFixture()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        while (directory is not null && !File.Exists(Path.Combine(directory.FullName, "Tests", "fixtures", "whisper-timing-constants.json")))
        {
            directory = directory.Parent;
        }
        Assert.NotNull(directory);
        using var document = JsonDocument.Parse(File.ReadAllText(Path.Combine(directory!.FullName, "Tests", "fixtures", "whisper-timing-constants.json")));
        var detection = document.RootElement.GetProperty("profileDetection");
        Assert.Equal(SubtitleTimingProfileDetector.DetectionSpeechOnsetDelaySeconds, detection.GetProperty("speechOnsetDelaySeconds").GetDouble());
        Assert.Equal(SubtitleTimingProfileDetector.DetectionSpeechHoldToNextSeconds, detection.GetProperty("speechHoldToNextSeconds").GetDouble());
        Assert.Equal(
            LocalAsrSubtitleTimingPlanner.Thresholds(SubtitleTimingProfile.Speech),
            SubtitleTimingProfileDetector.DetectionThresholds with
            {
                OnsetDelaySeconds = WhisperCueRetimer.OnsetDelaySeconds,
                HoldToNextSeconds = WhisperCueRetimer.HoldToNextSeconds,
            });
    }
}
