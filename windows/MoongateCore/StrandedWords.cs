namespace Moongate.Core;

/// <summary>
/// Before translation, a line of one or two words that a short pause cut off is read with the
/// line it belongs to. Mirror of the Swift <c>StrandedWords</c>
/// (Sources/MoongateCore/Subtitles/StrandedWords.swift).
///
/// Recognition (and a platform's automatic captions) cut a line at every pause, so a clause can
/// start with a line of its own: "in" (0.7 s), then "weapons of mass destruction, right?".
/// Translated line by line, the one word has to carry its clause, which the model then writes
/// into it or into the line before: the Chinese runs ahead of what is said and is gone before it
/// can be read. Merged first, the clause is one line and the translation has nothing to move.
///
/// A fragment that does not end a sentence starts the next line; one that ends a sentence
/// closes the line before, when that line is still open; a line of its own ("Exactly." after a
/// full stop) stays. Only for text written with spaces between words. Times never change.
/// </summary>
public static class StrandedWords
{
    public const int MaxWords = 2;
    public const double MaxGapSeconds = 1.0;
    public const double MaxMergedSeconds = SubtitleTimingPlanner.NormalReadableCueSeconds;

    private sealed class Line
    {
        public required string Start;
        public required string End;
        public double StartSeconds;
        public double EndSeconds;
        public required string Text;
        public required IReadOnlyList<SubtitleCueSourceFragment> Fragments;
        public bool Merged;
    }

    public static List<SubtitleCue> Merge(List<SubtitleCue> cues)
    {
        if (cues.Count < 2) return cues;
        var lines = new List<Line>(cues.Count);
        foreach (var cue in cues)
        {
            var start = SrtTools.SrtTimeToSeconds(cue.Start);
            var end = SrtTools.SrtTimeToSeconds(cue.End);
            if (start is null || end is null) return cues;
            lines.Add(new Line
            {
                Start = cue.Start, End = cue.End, StartSeconds = start.Value, EndSeconds = end.Value,
                Text = cue.Text, Fragments = cue.SourceFragments,
            });
        }

        static Line Joined(Line first, Line second) => new()
        {
            Start = first.Start,
            End = second.End,
            StartSeconds = first.StartSeconds,
            EndSeconds = Math.Max(first.EndSeconds, second.EndSeconds),
            Text = first.Text.Trim() + " " + second.Text.Trim(),
            // Word times are kept only when both parts have them.
            Fragments = first.Fragments.Count == 0 || second.Fragments.Count == 0
                ? [] : [.. first.Fragments, .. second.Fragments],
            Merged = true,
        };
        static bool Fits(Line first, Line second)
        {
            var gap = second.StartSeconds - first.EndSeconds;
            return gap >= -0.001
                && gap <= MaxGapSeconds
                && Math.Max(first.EndSeconds, second.EndSeconds) - first.StartSeconds <= MaxMergedSeconds;
        }

        var output = new List<Line>(lines.Count);
        for (var index = 0; index < lines.Count; index++)
        {
            var line = lines[index];
            if (IsFragment(line.Text))
            {
                var closes = EndsSentence(line.Text);
                if (!closes && index + 1 < lines.Count && Fits(line, lines[index + 1]))
                {
                    // Into the next line; that line is looked at again, so a run of fragments
                    // ("so" "the") gathers into it.
                    lines[index + 1] = Joined(line, lines[index + 1]);
                    continue;
                }
                if (output.Count > 0 && !EndsSentence(output[^1].Text) && Fits(output[^1], line))
                {
                    output[^1] = Joined(output[^1], line);
                    continue;
                }
            }
            output.Add(line);
        }
        if (!output.Any(l => l.Merged)) return cues;
        return output.Select((line, position) =>
            new SubtitleCue(position + 1, line.Start, line.End, line.Text, line.Fragments)).ToList();
    }

    /// <summary>One or two words, and nothing in Chinese, Japanese or Korean.</summary>
    public static bool IsFragment(string text)
    {
        if (SubtitleTimingPlanner.ContainsCjkText(text)) return false;
        var count = Words(text);
        return count >= 1 && count <= MaxWords;
    }

    public static int Words(string text) =>
        text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)
            .Count(word => word.Any(char.IsLetterOrDigit));

    /// <summary>Ends with a full stop, a question or exclamation mark or an ellipsis, closing
    /// quotes and brackets aside.</summary>
    public static bool EndsSentence(string text)
    {
        var trimmed = text.Trim().TrimEnd('"', '\'', '”', '’', ')', ']', '】', '」', '』');
        return trimmed.Length > 0 && ".?!…。？！".Contains(trimmed[^1]);
    }
}
