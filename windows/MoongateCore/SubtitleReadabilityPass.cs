using System.Globalization;
using System.Text;

namespace Moongate.Core;

/// <summary>
/// Output-stage readability pass for translated subtitles. Mirror of the Swift
/// <c>SubtitleReadabilityPass</c> (Sources/MoongateCore/Subtitles/SubtitleReadabilityPass.swift).
///
/// Runs once, after the translated lines are final and before the SRT is written. It gives a
/// cue enough time to be read (by extending into the silence after it, then by borrowing spare
/// time from the next cue), folds punctuation-only cues into a nearby neighbour, and merges a cue that
/// is still far too short into an adjacent one. It never drops text, never moves a cue's start
/// earlier and never creates an overlap.
///
/// Pure and deterministic: all arithmetic is in whole milliseconds. Both platforms are checked
/// against <c>Tests/fixtures/readability-pass.json</c>.
/// </summary>
public static class SubtitleReadabilityPass
{
    /// <summary>
    /// Every tunable of the pass. The reading-speed and minimum-duration values match
    /// tools/subtitle_timing_eval/subtitle_timing_eval/readability.py.
    /// </summary>
    public sealed record Constants
    {
        public double CjkCharactersPerSecond { get; init; } = 11.0;
        public double CjkMinimumDurationSeconds { get; init; } = 0.9;
        public double OtherCharactersPerSecond { get; init; } = 21.0;
        public double OtherMinimumDurationSeconds { get; init; } = 0.8;
        public double MaximumRequiredSeconds { get; init; } = 6.0;
        /// <summary>Silence kept between an extended cue and the next one.</summary>
        public double MinimumGapSeconds { get; init; } = 0.08;
        public double MaximumExtensionSeconds { get; init; } = 1.5;
        /// <summary>Borrowing only happens across a gap this small (the cues are back to back).</summary>
        public double BorrowMaximumGapSeconds { get; init; } = 0.10;
        public double MaximumBorrowSeconds { get; init; } = 0.40;
        /// <summary>A cue is merged only when it is shorter than this ...</summary>
        public double MergeBelowDurationSeconds { get; init; } = 0.7;
        /// <summary>... or shorter than this share of the time it needs.</summary>
        public double MergeBelowRequiredRatio { get; init; } = 0.6;
        public double MergeMaximumGapSeconds { get; init; } = 0.35;
        public int MergeMaximumCjkVisibleCount { get; init; } = 28;
        public int MergeMaximumOtherVisibleCount { get; init; } = 84;
        public double MergeMaximumSpanSeconds { get; init; } = 7.0;

        public static Constants Standard { get; } = new();
    }

    /// <param name="Translation">The translated line; null when the translation fell back to the source.</param>
    public readonly record struct Cue(int StartMilliseconds, int EndMilliseconds, string Source, string? Translation);

    /// <summary>A result cue together with the input positions it was built from.</summary>
    internal sealed record TrackedCue(Cue Cue, IReadOnlyList<int> Origins);

    /// <param name="targetLanguage">Language code of the translation (zh-Hans, en, ...).</param>
    /// <param name="keepsLineStructure">True for song lyrics; cues are then never merged.</param>
    public static List<Cue> Apply(
        IReadOnlyList<Cue> cues,
        string? targetLanguage,
        bool keepsLineStructure = false,
        Constants? constants = null) =>
        ApplyTracked(cues, targetLanguage, keepsLineStructure, constants ?? Constants.Standard)
            .Select(item => item.Cue)
            .ToList();

    // MARK: - Text measures

    /// <summary>
    /// Characters a viewer has to read: everything except whitespace, punctuation and combining
    /// marks. Counted per Unicode scalar so that both platforms agree.
    /// </summary>
    public static int VisibleCount(string text)
    {
        var count = 0;
        foreach (var rune in text.EnumerateRunes())
        {
            if (IsVisible(rune)) count++;
        }
        return count;
    }

    /// <summary>The line the viewer reads first: the translation, or the source when it is missing.</summary>
    public static string ReadingText(Cue cue) =>
        cue.Translation is { } translation && !IsBlank(translation) ? translation : cue.Source;

    /// <summary>True when the cue has text but neither line carries a letter or a digit.</summary>
    public static bool IsPunctuationOnly(Cue cue)
    {
        var translation = cue.Translation ?? "";
        if (HasLetterOrDigit(cue.Source) || HasLetterOrDigit(translation)) return false;
        return !IsBlank(cue.Source) || !IsBlank(translation);
    }

    public static bool UsesCjkReadingSpeed(Cue cue, string? targetLanguage)
    {
        if (cue.Translation is { } translation && !IsBlank(translation))
        {
            var code = (targetLanguage ?? "").Trim().ToLowerInvariant();
            if (code.Length > 0)
            {
                return CjkLanguagePrefixes.Any(prefix => code.StartsWith(prefix, StringComparison.Ordinal));
            }
            return LooksCjk(translation);
        }
        return LooksCjk(cue.Source);
    }

    /// <summary>Time the cue needs on screen, in milliseconds.</summary>
    public static int RequiredMilliseconds(Cue cue, string? targetLanguage, Constants? constants = null)
    {
        var c = constants ?? Constants.Standard;
        var cjk = UsesCjkReadingSpeed(cue, targetLanguage);
        var rate = cjk ? c.CjkCharactersPerSecond : c.OtherCharactersPerSecond;
        var floor = cjk ? c.CjkMinimumDurationSeconds : c.OtherMinimumDurationSeconds;
        var reading = VisibleCount(ReadingText(cue)) / rate;
        return Milliseconds(Math.Min(Math.Max(floor, reading), c.MaximumRequiredSeconds));
    }

    // MARK: - Pass

    private sealed class Item
    {
        public Cue Cue;
        public List<int> Origins = [];
        // How far the end has already moved by extension / by borrowing, so the caps hold for
        // the whole run and not per round.
        public int Extended;
        public int Borrowed;

        public int Duration => Cue.EndMilliseconds - Cue.StartMilliseconds;
    }

    internal static List<TrackedCue> ApplyTracked(
        IReadOnlyList<Cue> cues,
        string? targetLanguage,
        bool keepsLineStructure,
        Constants constants)
    {
        var items = cues.Select((cue, index) => new Item { Cue = cue, Origins = [index] }).ToList();
        var minimumGap = Milliseconds(constants.MinimumGapSeconds);
        var maximumExtension = Milliseconds(constants.MaximumExtensionSeconds);
        var borrowMaximumGap = Milliseconds(constants.BorrowMaximumGapSeconds);
        var maximumBorrow = Milliseconds(constants.MaximumBorrowSeconds);
        var mergeBelowDuration = Milliseconds(constants.MergeBelowDurationSeconds);
        var mergeMaximumGap = Milliseconds(constants.MergeMaximumGapSeconds);
        var mergeMaximumSpan = Milliseconds(constants.MergeMaximumSpanSeconds);

        int Required(Item item) => RequiredMilliseconds(item.Cue, targetLanguage, constants);

        // Step 1: a punctuation-only cue joins the spoken cue right before it, or else the one
        // right after it. "Right" means within the merge gap: a pause or reaction cue ("...",
        // "?!") far from any line stays its own cue, so no line is stretched across a silence to
        // reach it.
        bool FoldPunctuationOnlyCues()
        {
            var changed = false;
            var index = 0;
            while (index < items.Count)
            {
                var item = items[index];
                if (!IsPunctuationOnly(item.Cue))
                {
                    index++;
                    continue;
                }
                if (index > 0 && !IsPunctuationOnly(items[index - 1].Cue))
                {
                    var previous = items[index - 1];
                    // Cover the folded cue's time, without running into the cue after it.
                    var end = Math.Max(previous.Cue.EndMilliseconds, item.Cue.EndMilliseconds);
                    if (index + 1 < items.Count && end > items[index + 1].Cue.StartMilliseconds)
                    {
                        end = Math.Max(previous.Cue.EndMilliseconds, items[index + 1].Cue.StartMilliseconds);
                    }
                    var spanLimit = previous.Cue.StartMilliseconds + mergeMaximumSpan;
                    // Past the span limit only a stray fragment (a split-off quote) is still
                    // folded, and the line is not stretched beyond the limit; a long pause cue
                    // keeps its own time.
                    if (item.Cue.StartMilliseconds - previous.Cue.EndMilliseconds <= mergeMaximumGap
                        && (end <= spanLimit || item.Duration < mergeBelowDuration))
                    {
                        previous.Cue = previous.Cue with
                        {
                            EndMilliseconds = Math.Max(previous.Cue.EndMilliseconds, Math.Min(end, spanLimit)),
                            Source = previous.Cue.Source + item.Cue.Source,
                            Translation = previous.Cue.Translation is { } existing
                                ? existing + (item.Cue.Translation ?? item.Cue.Source)
                                : null,
                        };
                        previous.Origins.AddRange(item.Origins);
                        items.RemoveAt(index);
                        changed = true;
                        continue;
                    }
                }
                if (index + 1 < items.Count && !IsPunctuationOnly(items[index + 1].Cue)
                    && items[index + 1].Cue.StartMilliseconds - item.Cue.EndMilliseconds <= mergeMaximumGap)
                {
                    // The next cue keeps its start; only the text moves.
                    var next = items[index + 1];
                    next.Cue = next.Cue with
                    {
                        Source = item.Cue.Source + next.Cue.Source,
                        Translation = next.Cue.Translation is { } translation
                            ? (item.Cue.Translation ?? item.Cue.Source) + translation
                            : null,
                    };
                    next.Origins.InsertRange(0, item.Origins);
                    items.RemoveAt(index);
                    changed = true;
                    continue;
                }
                index++;
            }
            return changed;
        }

        // Step 2: extend a short cue into the silence after it.
        bool ExtendIntoGaps()
        {
            var changed = false;
            for (var index = 0; index < items.Count; index++)
            {
                var item = items[index];
                var need = Required(item);
                if (item.Duration >= need) continue;
                var limit = Math.Min(
                    item.Cue.StartMilliseconds + need,
                    item.Cue.EndMilliseconds + (maximumExtension - item.Extended));
                if (index + 1 < items.Count)
                {
                    limit = Math.Min(limit, items[index + 1].Cue.StartMilliseconds - minimumGap);
                }
                if (limit <= item.Cue.EndMilliseconds) continue;
                item.Extended += limit - item.Cue.EndMilliseconds;
                item.Cue = item.Cue with { EndMilliseconds = limit };
                changed = true;
            }
            return changed;
        }

        // Step 3: move the boundary with a back-to-back next cue that has time to spare.
        bool BorrowFromNext()
        {
            var changed = false;
            for (var index = 0; index + 1 < items.Count; index++)
            {
                var item = items[index];
                var next = items[index + 1];
                var deficit = Required(item) - item.Duration;
                if (deficit <= 0) continue;
                var gap = next.Cue.StartMilliseconds - item.Cue.EndMilliseconds;
                if (gap < 0 || gap > borrowMaximumGap) continue;
                var slack = next.Duration - Required(next);
                var shift = Math.Min(deficit, Math.Min(slack, maximumBorrow - item.Borrowed));
                if (shift <= 0) continue;
                item.Cue = item.Cue with { EndMilliseconds = item.Cue.EndMilliseconds + shift };
                item.Borrowed += shift;
                next.Cue = next.Cue with { StartMilliseconds = next.Cue.StartMilliseconds + shift };
                changed = true;
            }
            return changed;
        }

        bool IsBadlyUnreadable(Item item) =>
            item.Duration < mergeBelowDuration
            || (double)item.Duration < constants.MergeBelowRequiredRatio * Required(item);

        Item? Merged(Item left, Item right)
        {
            // A cue that fell back to its source is not mixed with a translated one: the merged
            // translation line would repeat the source text.
            if ((left.Cue.Translation is null) != (right.Cue.Translation is null)) return null;
            // Punctuation-only cues are step 1's business (joined without a space, or left alone).
            if (IsPunctuationOnly(left.Cue) || IsPunctuationOnly(right.Cue)) return null;
            if (right.Cue.StartMilliseconds - left.Cue.EndMilliseconds > mergeMaximumGap) return null;
            if (right.Cue.EndMilliseconds - left.Cue.StartMilliseconds > mergeMaximumSpan) return null;
            string? translation = null;
            if (left.Cue.Translation is { } leftTranslation && right.Cue.Translation is { } rightTranslation)
            {
                translation = JoinedLine(leftTranslation, rightTranslation);
            }
            var cue = new Cue(
                left.Cue.StartMilliseconds,
                Math.Max(left.Cue.EndMilliseconds, right.Cue.EndMilliseconds),
                JoinedLine(left.Cue.Source, right.Cue.Source),
                translation);
            var limit = UsesCjkReadingSpeed(cue, targetLanguage)
                ? constants.MergeMaximumCjkVisibleCount
                : constants.MergeMaximumOtherVisibleCount;
            if (VisibleCount(ReadingText(cue)) > limit) return null;
            return new Item
            {
                Cue = cue,
                Origins = [.. left.Origins, .. right.Origins],
                // The merged cue ends where the right one ends, so it inherits its caps.
                Extended = right.Extended,
                Borrowed = right.Borrowed,
            };
        }

        // Step 4: merge a cue that is still badly unreadable into a neighbour.
        bool MergeUnreadableCues()
        {
            var changed = false;
            var index = 0;
            while (index < items.Count)
            {
                if (!IsBadlyUnreadable(items[index]))
                {
                    index++;
                    continue;
                }
                var withPrevious = index > 0 ? Merged(items[index - 1], items[index]) : null;
                var withNext = index + 1 < items.Count ? Merged(items[index], items[index + 1]) : null;
                var usePrevious = withPrevious is not null;
                if (withPrevious is not null && withNext is not null)
                {
                    // Lower characters per second wins; a tie goes to the previous cue.
                    var previousCount = (long)VisibleCount(ReadingText(withPrevious.Cue));
                    var nextCount = (long)VisibleCount(ReadingText(withNext.Cue));
                    usePrevious = previousCount * Math.Max(withNext.Duration, 1)
                        <= nextCount * Math.Max(withPrevious.Duration, 1);
                }
                if (usePrevious && withPrevious is not null)
                {
                    items[index - 1] = withPrevious;
                    items.RemoveAt(index);
                    index--;
                    changed = true;
                }
                else if (withNext is not null)
                {
                    items[index] = withNext;
                    items.RemoveAt(index + 1);
                    changed = true;
                }
                else
                {
                    index++;
                }
            }
            return changed;
        }

        // The first round is steps 1, 2, 3, 4 in order. Later rounds only pick up what an earlier
        // step made possible (step 5: a merged cue is extended again; a punctuation-only cue an
        // extended line now reaches is folded), until nothing moves. Ends and starts
        // only move later and the cue count only falls, so this settles quickly; the bound is a
        // safety net.
        for (var round = 0; round < 32; round++)
        {
            var changed = FoldPunctuationOnlyCues();
            if (ExtendIntoGaps()) changed = true;
            if (BorrowFromNext()) changed = true;
            if (!keepsLineStructure && MergeUnreadableCues()) changed = true;
            if (!changed) break;
        }
        return items.Select(item => new TrackedCue(item.Cue, item.Origins)).ToList();
    }

    // MARK: - Helpers

    private static readonly string[] CjkLanguagePrefixes = ["zh", "ja", "ko", "yue", "cmn"];

    internal static int Milliseconds(double seconds) =>
        (int)Math.Round(seconds * 1000, MidpointRounding.AwayFromZero);

    private static bool IsBlank(string text)
    {
        foreach (var rune in text.EnumerateRunes())
        {
            if (!IsSeparator(rune)) return false;
        }
        return true;
    }

    private static bool IsSeparator(Rune rune) => Rune.GetUnicodeCategory(rune) is
        UnicodeCategory.SpaceSeparator or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator
        or UnicodeCategory.Control or UnicodeCategory.Format;

    private static bool IsVisible(Rune rune) => Rune.GetUnicodeCategory(rune) is not (
        UnicodeCategory.SpaceSeparator or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator
        or UnicodeCategory.Control or UnicodeCategory.Format
        or UnicodeCategory.ConnectorPunctuation or UnicodeCategory.DashPunctuation
        or UnicodeCategory.OpenPunctuation or UnicodeCategory.ClosePunctuation
        or UnicodeCategory.InitialQuotePunctuation or UnicodeCategory.FinalQuotePunctuation
        or UnicodeCategory.OtherPunctuation
        or UnicodeCategory.NonSpacingMark or UnicodeCategory.EnclosingMark);

    private static bool HasLetterOrDigit(string text)
    {
        foreach (var rune in text.EnumerateRunes())
        {
            if (Rune.GetUnicodeCategory(rune) is
                UnicodeCategory.UppercaseLetter or UnicodeCategory.LowercaseLetter or UnicodeCategory.TitlecaseLetter
                or UnicodeCategory.ModifierLetter or UnicodeCategory.OtherLetter
                or UnicodeCategory.DecimalDigitNumber or UnicodeCategory.LetterNumber or UnicodeCategory.OtherNumber)
            {
                return true;
            }
        }
        return false;
    }

    /// <summary>Same ranges as CJK_RE in the timing-eval tool: Han, kana, Hangul syllables.</summary>
    private static bool IsCjk(Rune rune) => rune.Value is
        (>= 0x3400 and <= 0x4DBF) or (>= 0x4E00 and <= 0x9FFF) or (>= 0x3040 and <= 0x30FF) or (>= 0xAC00 and <= 0xD7AF);

    /// <summary>At least 30% of the non-space characters are CJK (the eval tool's rule).</summary>
    private static bool LooksCjk(string text)
    {
        var total = 0;
        var cjk = 0;
        foreach (var rune in text.EnumerateRunes())
        {
            if (IsSeparator(rune)) continue;
            total++;
            if (IsCjk(rune)) cjk++;
        }
        return total > 0 && cjk * 10 >= total * 3;
    }

    /// <summary>
    /// Joins two lines with one space; line breaks inside either side become a space, so a merged
    /// cue never has more than one line per language.
    /// </summary>
    private static string JoinedLine(string left, string right) =>
        string.Join(" ", new[] { SingleLine(left), SingleLine(right) }.Where(part => part.Length > 0));

    private static string SingleLine(string text) =>
        string.Join(" ", text.Split(['\n', '\r'])
            .Select(part => part.Trim(' ', '\t'))
            .Where(part => part.Length > 0));

    // MARK: - Translator adapter

    /// <summary>
    /// Runs the pass on the translator's aligned lists and returns them in the same shape (still
    /// one translated line per cue). Cues the pass did not touch keep their original timestamps
    /// character for character. Input the pass cannot read (mismatched counts, an unparsable
    /// timestamp) is returned unchanged.
    /// </summary>
    internal static (List<SubtitleCue> Cues, List<(string Text, bool UsedSourceFallback)> TranslatedLines) Apply(
        IReadOnlyList<SubtitleCue> cues,
        IReadOnlyList<(string Text, bool UsedSourceFallback)> translatedLines,
        string? targetLanguage,
        bool keepsLineStructure,
        Constants? constants = null)
    {
        var unchanged = (cues.ToList(), translatedLines.ToList());
        if (cues.Count == 0 || cues.Count != translatedLines.Count) return unchanged;
        var input = new List<Cue>(cues.Count);
        for (var index = 0; index < cues.Count; index++)
        {
            var start = SrtTools.SrtTimeToSeconds(cues[index].Start);
            var end = SrtTools.SrtTimeToSeconds(cues[index].End);
            if (start is null || end is null) return unchanged;
            input.Add(new Cue(
                Milliseconds(start.Value),
                Milliseconds(end.Value),
                cues[index].Text,
                translatedLines[index].UsedSourceFallback ? null : translatedLines[index].Text));
        }
        var result = ApplyTracked(input, targetLanguage, keepsLineStructure, constants ?? Constants.Standard);
        var renumber = result.Count != cues.Count;
        var outputCues = new List<SubtitleCue>(result.Count);
        var outputLines = new List<(string Text, bool UsedSourceFallback)>(result.Count);
        for (var position = 0; position < result.Count; position++)
        {
            var tracked = result[position];
            if (tracked.Origins.Count == 0) continue;
            var first = tracked.Origins[0];
            var last = tracked.Origins[^1];
            var startUnchanged = tracked.Cue.StartMilliseconds == input[first].StartMilliseconds;
            var endUnchanged = tracked.Cue.EndMilliseconds == input[last].EndMilliseconds;
            outputCues.Add(new SubtitleCue(
                renumber ? position + 1 : cues[first].Index,
                startUnchanged ? cues[first].Start : SrtTools.SecondsToSrtTime(tracked.Cue.StartMilliseconds / 1000.0),
                endUnchanged ? cues[last].End : SrtTools.SecondsToSrtTime(tracked.Cue.EndMilliseconds / 1000.0),
                tracked.Cue.Source,
                tracked.Origins.SelectMany(origin => cues[origin].SourceFragments).ToList()));
            outputLines.Add(tracked.Cue.Translation is { } translation
                ? (translation, false)
                : (tracked.Cue.Source, true));
        }
        return (outputCues, outputLines);
    }
}
