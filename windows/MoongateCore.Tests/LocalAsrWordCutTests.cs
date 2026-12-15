using System.Text.Json;
using Moongate.Core;

namespace MoongateCore.Tests;

/// <summary>Mirror of Swift LocalASRWordCutTests. Synthetic fragments only.</summary>
public class LocalAsrWordCutTests
{
    private static SubtitleCueSourceFragment F(string text, double start, double end) => new(start, end, text);

    private static IReadOnlyList<SubtitleCue> Plan(params SubtitleCueSourceFragment[] fragments) =>
        LocalAsrSubtitleTimingPlanner.PlanCues(fragments, 30, SubtitleTimingProfile.Speech);

    [Fact]
    public void CjkPunctuationJoinsTheFragmentBeforeAndEndsTheSentence()
    {
        var joined = LocalAsrSubtitleTimingPlanner.AttachingPunctuationFragments(
            [F("今日は", 0.0, 0.6), F("晴れ", 0.6, 1.2), F("。", 1.2, 1.25), F("明日は", 1.4, 2.0)]);
        Assert.Equal(["今日は", "晴れ。", "明日は"], joined.Select(f => f.Text).ToArray());
        Assert.Equal(1.2, joined[1].EndSeconds);

        var cues = Plan(
            F("今日は", 0.0, 0.8), F("いい", 0.8, 1.4), F("天気です", 1.4, 2.6), F("。", 2.6, 2.65),
            F("明日も", 2.8, 3.6), F("晴れる", 3.6, 4.4), F("でしょう", 4.4, 5.6));
        Assert.Equal(["今日はいい天気です。", "明日も晴れるでしょう"], cues.Select(c => c.Text).ToArray());
    }

    [Fact]
    public void MarksThatDoNotBelongToCjkTextAreStillDropped()
    {
        var joined = LocalAsrSubtitleTimingPlanner.AttachingPunctuationFragments(
            [F("？", 0.0, 0.1), F("こんにちは", 0.2, 1.0), F("?", 6.0, 9.0), F("hello", 10.0, 10.5), F(".", 10.5, 10.6)]);
        Assert.Equal(["？", "こんにちは", "?", "hello", "."], joined.Select(f => f.Text).ToArray());
        Assert.Equal(["こんにちは"], Plan(F("？", 0.0, 0.1), F("こんにちは", 0.2, 1.4), F("?", 6.0, 9.0)).Select(c => c.Text).ToArray());
    }

    [Fact]
    public void WordHeadCutOffByAPauseMovesBeforeTheRestOfTheWord()
    {
        // 食|べる: a kanji stem cut from its okurigana by a pause (both ports' word boundaries agree).
        var cues = Plan(F("これを", 0.0, 1.2), F("食", 1.2, 1.6), F("べる", 2.6, 3.0), F("です", 3.0, 3.6));
        Assert.Equal(["これを", "食べるです"], cues.Select(c => c.Text).ToArray());
        var moved = cues[^1].SourceFragments[0];
        Assert.Equal("食", moved.Text);
        Assert.Equal(2.6 - LocalAsrSubtitleTimingPlanner.WordHeadReanchorStepSeconds, moved.StartSeconds, 9);
        Assert.Equal(2.6, moved.EndSeconds, 9);
    }

    [Fact]
    public void AParticleBeforeAPauseStaysWhereItIs()
    {
        // ね|そう is two words; the Windows word-boundary heuristic cannot tell, so nothing moves.
        Assert.Equal(
            ["いいですね", "そうです"],
            Plan(F("いい", 0.0, 0.6), F("です", 0.6, 1.2), F("ね", 1.2, 1.5), F("そう", 2.5, 3.0), F("です", 3.0, 3.6)).Select(c => c.Text).ToArray());
    }

    [Fact]
    public void LatinTextIsLeftAlone()
    {
        Assert.Equal(
            ["this is a", "test line"],
            Plan(F("this", 0.0, 0.4), F("is", 0.4, 0.6), F("a", 0.6, 0.7), F("test", 1.7, 2.2), F("line", 2.2, 2.6)).Select(c => c.Text).ToArray());
    }

    [Fact]
    public void ConstantsMatchCrossPlatformFixture()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        while (directory is not null && !File.Exists(Path.Combine(directory.FullName, "Tests", "fixtures", "whisper-timing-constants.json")))
        {
            directory = directory.Parent;
        }
        Assert.NotNull(directory);
        using var document = JsonDocument.Parse(File.ReadAllText(Path.Combine(directory!.FullName, "Tests", "fixtures", "whisper-timing-constants.json")));
        var root = document.RootElement;
        Assert.Equal(LocalAsrSubtitleTimingPlanner.WordHeadReanchorMaxCharacters, root.GetProperty("wordHeadReanchor").GetProperty("maxCharacters").GetInt32());
        Assert.Equal(LocalAsrSubtitleTimingPlanner.WordHeadReanchorStepSeconds, root.GetProperty("wordHeadReanchor").GetProperty("stepSeconds").GetDouble());
        Assert.Equal(
            LocalAsrSubtitleTimingPlanner.AttachablePunctuation.Select(c => c.ToString()).ToArray(),
            root.GetProperty("cjkAttachablePunctuation").EnumerateArray().Select(e => e.GetString()!).ToArray());
        Assert.Equal(LocalAsrSubtitleTimingPlanner.AttachablePunctuationMaxGapSeconds, root.GetProperty("cjkAttachablePunctuationMaxGapSeconds").GetDouble());
    }
}
