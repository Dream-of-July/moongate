using Moongate.Core;
using System.Text.Json;

namespace MoongateCore.Tests;

public class NumericBoundaryTests
{
    [Fact]
    public void ParserRestartsMissingIndicesAfterLargestExplicitIndex()
    {
        var raw = $"""
            {int.MaxValue}
            00:00:01,000 --> 00:00:02,000
            Largest index

            00:00:03,000 --> 00:00:04,000
            Missing index

            7
            00:00:05,000 --> 00:00:06,000
            Explicit index

            00:00:07,000 --> 00:00:08,000
            Following index
            """;

        var cues = SrtTools.ParseSrt(raw);

        Assert.Equal([int.MaxValue, 1, 7, 8], cues.Select(cue => cue.Index));
        Assert.Equal(["Largest index", "Missing index", "Explicit index", "Following index"], cues.Select(cue => cue.Text));
    }

    [Fact]
    public void FormatterBoundsUnsafeTimesToExistingTwoDigitHourFormat()
    {
        (double Seconds, string Expected)[] cases =
        [
            (-1, "00:00:00,000"),
            (double.NegativeInfinity, "00:00:00,000"),
            (double.NaN, "00:00:00,000"),
            (0.0005, "00:00:00,001"),
            (359_999.999, "99:59:59,999"),
            (359_999.9996, "99:59:59,999"),
            (1e20, "99:59:59,999"),
            (double.MaxValue, "99:59:59,999"),
            (double.PositiveInfinity, "99:59:59,999"),
        ];

        foreach (var (seconds, expected) in cases)
        {
            Assert.Equal(expected, SrtTools.SecondsToSrtTime(seconds));
        }
    }

    [Fact]
    public void TimeParserRejectsNonFiniteAndUnsupportedHourValues()
    {
        // Existing SRT/VTT time-line parsers support one or two hour digits.
        foreach (var time in new[] { "00:00:NaN", "00:00:Infinity", "00:00:1e20", "100:00:00,000", $"{int.MaxValue}:00:00,000" })
        {
            Assert.Null(SrtTools.SrtTimeToSeconds(time));
        }
        Assert.Equal(359_999.999, SrtTools.SrtTimeToSeconds("99:59:59,999"));
    }

    [Fact]
    public void AsrMapperDropsUnsupportedWordTimesBeforePlanning()
    {
        var transcript = MakeTranscript(
        [
            new AsrWord { Text = "Valid speech.", StartSeconds = 1, EndSeconds = 2 },
            new AsrWord { Text = "Unsupported onset.", StartSeconds = 1e20, EndSeconds = 1e20 },
            new AsrWord { Text = "Unsupported end.", StartSeconds = 2, EndSeconds = 1e20 },
            new AsrWord { Text = "Infinite end.", StartSeconds = 2, EndSeconds = double.PositiveInfinity },
        ]);

        Assert.Equal(["Valid speech."], AsrTranscriptMapper.SourceFragments(transcript).Select(fragment => fragment.Text));
        Assert.Equal(["Valid speech."], AsrTranscriptMapper.SourceCues(transcript).Select(cue => cue.Text));
    }

    [Fact]
    public void AsrMapperRejectsUnsupportedDurationBeforePlanning()
    {
        foreach (var duration in new[] { double.NaN, double.PositiveInfinity, double.NegativeInfinity, -1, 360_000, 1e20 })
        {
            var transcript = MakeTranscript(
                [new AsrWord { Text = "Valid speech.", StartSeconds = 1, EndSeconds = 2 }],
                duration);

            Assert.Empty(AsrTranscriptMapper.SourceCues(transcript));
        }
    }

    [Fact]
    public void AsrMapperPreservesSupportedLongVideoTimes()
    {
        var transcript = MakeTranscript(
            [new AsrWord { Text = "Late speech.", StartSeconds = 359_990, EndSeconds = 359_991 }],
            359_999.999);

        var cue = Assert.Single(AsrTranscriptMapper.SourceCues(transcript));

        Assert.Equal("Late speech.", cue.Text);
        Assert.Equal("99:59:50,000", cue.Start);
    }

    [Fact]
    public void AsrMapperIgnoresUnsupportedSilenceTimes()
    {
        var transcript = MakeTranscript([new AsrWord { Text = "Valid speech.", StartSeconds = 1, EndSeconds = 2 }]);
        var constructed = new AsrAudioActivity([new AsrAudioActivityRange(0, 1e20)]);
        var decoded = JsonSerializer.Deserialize<AsrAudioActivity>(
            """{"silenceRanges":[{"startSeconds":0,"endSeconds":1e20}]}""", AsrJson.Options)!;

        foreach (var activity in new[] { constructed, decoded })
        {
            var cue = Assert.Single(AsrTranscriptMapper.SourceCues(transcript, SubtitleTimingProfile.Lyrics, activity));

            Assert.Equal("Valid speech.", cue.Text);
            Assert.Equal("00:00:01,000", cue.Start);
        }
    }

    private static AsrTranscript MakeTranscript(IReadOnlyList<AsrWord> words, double? duration = null) => new()
    {
        Id = "numeric-boundary",
        LanguageCode = "en",
        DurationSeconds = duration,
        Words = words,
        SourceModelId = "whisper.cpp:small-q5_1",
    };
}
