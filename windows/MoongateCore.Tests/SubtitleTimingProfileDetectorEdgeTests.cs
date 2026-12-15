using System.Text.Json;
using Moongate.Core;

namespace MoongateCore.Tests;

/// <summary>Mirror of Swift SubtitleTimingProfileDetectorEdgeTests. Synthetic lines.</summary>
public class SubtitleTimingProfileDetectorEdgeTests
{
    private static List<SubtitleCue> Lecture(Dictionary<int, string> special) =>
        Enumerable.Range(0, 30).Select(index => new SubtitleCue(
            index + 1,
            SrtTools.SecondsToSrtTime(index * 3.0),
            SrtTools.SecondsToSrtTime(index * 3.0 + 2.6),
            special.TryGetValue(index, out var text) ? text : "きょうはこのきょくのつくりかたをはなします。")).ToList();

    private static SubtitleTimingProfile Detect(List<SubtitleCue> cues) =>
        SubtitleTimingProfileDetector.Detect("講座 第3回.mp4", cues, "ja");

    [Fact]
    public void CreditWordsMidVideoAreSpeech()
    {
        Assert.Equal(SubtitleTimingProfile.Speech, Detect(Lecture([])));
        Assert.Equal(SubtitleTimingProfile.Speech, Detect(Lecture(new() { [15] = "ここで作詞と作曲を分けて考えます。" })));
        Assert.Equal(SubtitleTimingProfile.Speech, Detect(Lecture(new() { [0] = "作詞の話です。", [29] = "作曲の話でした。" })));
    }

    [Fact]
    public void CreditLineAtEitherEndIsBoilerplate()
    {
        Assert.Equal(SubtitleTimingProfile.JapaneseLyrics, Detect(Lecture(new() { [0] = "作詞・作曲 だれか" })));
        Assert.Equal(SubtitleTimingProfile.JapaneseLyrics, Detect(Lecture(new() { [1] = "作詞 だれか", [2] = "編曲 だれか" })));
        Assert.Equal(SubtitleTimingProfile.JapaneseLyrics, Detect(Lecture(new() { [28] = "作詞 だれか", [29] = "作曲 だれか" })));
        Assert.Equal(SubtitleTimingProfile.JapaneseLyrics, Detect(Lecture(new() { [27] = "作詞 初音ミク" })));
    }

    [Fact]
    public void ThanksForWatchingHasTheSameLimit()
    {
        const string thanks = "ご視聴ありがとうございました";
        Assert.Equal(SubtitleTimingProfile.Speech, Detect(Lecture(new() { [10] = thanks, [20] = thanks })));
        Assert.Equal(SubtitleTimingProfile.JapaneseLyrics, Detect(Lecture(new() { [0] = thanks, [1] = thanks })));
        Assert.Equal(SubtitleTimingProfile.JapaneseLyrics, Detect(Lecture(new() { [29] = thanks })));
        Assert.Equal(SubtitleTimingProfile.Speech, Detect(Lecture(new() { [0] = thanks })));
    }

    [Fact]
    public void EdgeCountMatchesCrossPlatformFixture()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        while (directory is not null && !File.Exists(Path.Combine(directory.FullName, "Tests", "fixtures", "whisper-timing-constants.json")))
        {
            directory = directory.Parent;
        }
        Assert.NotNull(directory);
        using var document = JsonDocument.Parse(File.ReadAllText(Path.Combine(directory!.FullName, "Tests", "fixtures", "whisper-timing-constants.json")));
        Assert.Equal(
            SubtitleTimingProfileDetector.CreditClusterEdgeCueCount,
            document.RootElement.GetProperty("profileDetection").GetProperty("creditClusterEdgeCueCount").GetInt32());
    }
}
