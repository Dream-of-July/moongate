using Moongate.Core;

namespace MoongateCore.Tests;

/// <summary>Mirror of the Swift StrandedWordsTests (the parts without a translator).</summary>
public class StrandedWordsTests
{
    private static SubtitleCue Cue(int index, string start, string end, string text) =>
        new(index, "00:00:" + start, "00:00:" + end, text);

    [Fact]
    public void AWordThatStartsAClauseJoinsTheLineAfterIt()
    {
        var merged = StrandedWords.Merge([
            Cue(1, "01,000", "02,600", "the interest governments have in nuclear weapons,"),
            Cue(2, "02,924", "03,594", "in"),
            Cue(3, "03,815", "06,304", "weapons of mass destruction, right?"),
            Cue(4, "06,436", "10,744", "And in locations on this planet"),
        ]);
        Assert.Equal(
            ["the interest governments have in nuclear weapons,", "in weapons of mass destruction, right?", "And in locations on this planet"],
            merged.Select(c => c.Text));
        Assert.Equal("00:00:02,924", merged[1].Start);
        Assert.Equal("00:00:06,304", merged[1].End);
        Assert.Equal([1, 2, 3], merged.Select(c => c.Index));
    }

    [Fact]
    public void AWordThatEndsASentenceClosesTheLineBefore()
    {
        var merged = StrandedWords.Merge([
            Cue(1, "01,000", "03,000", "I have to say I was really"),
            Cue(2, "03,080", "04,350", "surprised."),
            Cue(3, "04,400", "06,000", "I was in 2019,"),
        ]);
        Assert.Equal(["I have to say I was really surprised.", "I was in 2019,"], merged.Select(c => c.Text));
        Assert.Equal("00:00:04,350", merged[0].End);
    }

    [Fact]
    public void AShortSentenceOfItsOwnStays()
    {
        List<SubtitleCue> cues = [
            Cue(1, "01,000", "03,000", "That is the whole point."),
            Cue(2, "03,000", "03,850", "Exactly."),
            Cue(3, "03,850", "06,000", "And I'm sure we'll get into it."),
        ];
        Assert.Equal(cues.Select(c => c.Text), StrandedWords.Merge(cues).Select(c => c.Text));
    }

    [Fact]
    public void ARunOfFragmentsGathersIntoTheLineTheyStart()
    {
        var merged = StrandedWords.Merge([
            Cue(1, "01,000", "02,000", "We knew it."),
            Cue(2, "02,100", "02,600", "so"),
            Cue(3, "02,700", "03,200", "the"),
            Cue(4, "03,300", "05,000", "thing is that nobody asked."),
        ]);
        Assert.Equal(["We knew it.", "so the thing is that nobody asked."], merged.Select(c => c.Text));
    }

    [Fact]
    public void ALongPauseOrALongLineKeepsThemApart()
    {
        List<SubtitleCue> pause = [
            Cue(1, "01,000", "02,000", "Welcome back."),
            Cue(2, "02,600", "03,580", "Thank"),
            Cue(3, "05,090", "07,000", "you. Thank you for having me."),
        ];
        Assert.Equal(pause.Select(c => c.Text), StrandedWords.Merge(pause).Select(c => c.Text));
        List<SubtitleCue> longLine = [
            Cue(1, "01,000", "02,000", "We knew it."),
            Cue(2, "02,100", "02,600", "and"),
            Cue(3, "02,700", "11,500", "then it went on for a very long time without a single pause at all"),
        ];
        Assert.Equal(longLine.Select(c => c.Text), StrandedWords.Merge(longLine).Select(c => c.Text));
    }

    [Fact]
    public void ChineseJapaneseAndKoreanAreLeftAlone()
    {
        List<SubtitleCue> cues = [Cue(1, "01,000", "01,600", "好"), Cue(2, "01,700", "03,000", "我们继续")];
        Assert.Equal(cues.Select(c => c.Text), StrandedWords.Merge(cues).Select(c => c.Text));
    }
}
