using System.Text.Json;
using Moongate.Core;

namespace MoongateCore.Tests;

/// <summary>
/// The readability pass against the cross-platform contract Tests/fixtures/readability-pass.json
/// (the Swift SubtitleReadabilityPassTests loads the same file), plus its invariants and the
/// source-side fix that keeps a closing quote with its sentence.
/// </summary>
public class SubtitleReadabilityPassTests
{
    private static JsonDocument Fixture() =>
        JsonDocument.Parse(File.ReadAllText(Path.Combine(RepoRoot(), "Tests", "fixtures", "readability-pass.json")));

    private static List<SubtitleReadabilityPass.Cue> Cues(JsonElement array) =>
        array.EnumerateArray().Select(cue => new SubtitleReadabilityPass.Cue(
            cue.GetProperty("startMs").GetInt32(),
            cue.GetProperty("endMs").GetInt32(),
            cue.GetProperty("source").GetString()!,
            cue.GetProperty("translation").ValueKind == JsonValueKind.Null
                ? null
                : cue.GetProperty("translation").GetString())).ToList();

    [Fact]
    public void ConstantsMatchCrossPlatformFixture()
    {
        using var doc = Fixture();
        var expected = doc.RootElement.GetProperty("constants");
        var actual = SubtitleReadabilityPass.Constants.Standard;
        Assert.Equal(expected.GetProperty("cjkCharactersPerSecond").GetDouble(), actual.CjkCharactersPerSecond);
        Assert.Equal(expected.GetProperty("cjkMinimumDurationSeconds").GetDouble(), actual.CjkMinimumDurationSeconds);
        Assert.Equal(expected.GetProperty("otherCharactersPerSecond").GetDouble(), actual.OtherCharactersPerSecond);
        Assert.Equal(expected.GetProperty("otherMinimumDurationSeconds").GetDouble(), actual.OtherMinimumDurationSeconds);
        Assert.Equal(expected.GetProperty("maximumRequiredSeconds").GetDouble(), actual.MaximumRequiredSeconds);
        Assert.Equal(expected.GetProperty("minimumGapSeconds").GetDouble(), actual.MinimumGapSeconds);
        Assert.Equal(expected.GetProperty("maximumExtensionSeconds").GetDouble(), actual.MaximumExtensionSeconds);
        Assert.Equal(expected.GetProperty("borrowMaximumGapSeconds").GetDouble(), actual.BorrowMaximumGapSeconds);
        Assert.Equal(expected.GetProperty("maximumBorrowSeconds").GetDouble(), actual.MaximumBorrowSeconds);
        Assert.Equal(expected.GetProperty("mergeBelowDurationSeconds").GetDouble(), actual.MergeBelowDurationSeconds);
        Assert.Equal(expected.GetProperty("mergeBelowRequiredRatio").GetDouble(), actual.MergeBelowRequiredRatio);
        Assert.Equal(expected.GetProperty("mergeMaximumGapSeconds").GetDouble(), actual.MergeMaximumGapSeconds);
        Assert.Equal(expected.GetProperty("mergeMaximumCJKVisibleCount").GetInt32(), actual.MergeMaximumCjkVisibleCount);
        Assert.Equal(expected.GetProperty("mergeMaximumOtherVisibleCount").GetInt32(), actual.MergeMaximumOtherVisibleCount);
        Assert.Equal(expected.GetProperty("mergeMaximumSpanSeconds").GetDouble(), actual.MergeMaximumSpanSeconds);
        // 15 constants in the fixture, 15 asserted here: a new one must be added on both sides.
        Assert.Equal(15, expected.EnumerateObject().Count());
    }

    [Fact]
    public void FixtureCasesProduceExpectedCues()
    {
        using var doc = Fixture();
        var cases = doc.RootElement.GetProperty("cases").EnumerateArray().ToList();
        Assert.True(cases.Count >= 12);
        foreach (var item in cases)
        {
            var name = item.GetProperty("name").GetString();
            var actual = SubtitleReadabilityPass.Apply(
                Cues(item.GetProperty("input")),
                item.GetProperty("targetLanguage").GetString(),
                item.GetProperty("keepsLineStructure").GetBoolean());
            var expected = Cues(item.GetProperty("expected"));
            Assert.True(expected.SequenceEqual(actual),
                $"case {name}: expected [{string.Join("; ", expected)}] but got [{string.Join("; ", actual)}]");
        }
    }

    [Fact]
    public void ReapplyingThePassChangesNothingUnlessACapWasBinding()
    {
        using var doc = Fixture();
        foreach (var item in doc.RootElement.GetProperty("cases").EnumerateArray())
        {
            if (!item.GetProperty("stableOnReapply").GetBoolean()) continue;
            var target = item.GetProperty("targetLanguage").GetString();
            var lyrics = item.GetProperty("keepsLineStructure").GetBoolean();
            var once = SubtitleReadabilityPass.Apply(Cues(item.GetProperty("input")), target, lyrics);
            var twice = SubtitleReadabilityPass.Apply(once, target, lyrics);
            Assert.True(once.SequenceEqual(twice), $"case {item.GetProperty("name").GetString()}");
        }
    }

    // MARK: Invariants on generated input

    /// <summary>Same deterministic generator as the Swift test (no system randomness).</summary>
    private sealed class Generator(ulong seed)
    {
        private ulong _state = seed;

        public int Next(int bound)
        {
            unchecked { _state = _state * 6364136223846793005UL + 1442695040888963407UL; }
            return (int)((_state >> 33) % (ulong)bound);
        }
    }

    private static List<SubtitleReadabilityPass.Cue> GeneratedCues(ulong seed)
    {
        var generator = new Generator(seed);
        const string hanzi = "今天我们一起做小机器人它只用一节电池还能走路";
        string[] words = ["battery", "robot", "walks", "today", "we", "build", "a", "tiny", "one"];
        string[] punctuation = ["”", "。", "...", "?!", "—"];
        int[] gaps = [0, 0, 40, 90, 200, 400, 900, 2500];
        int[] durations = [120, 250, 400, 650, 900, 1400, 2600, 5200];
        var cues = new List<SubtitleReadabilityPass.Cue>();
        var clock = 0;
        var count = 8 + generator.Next(40);
        for (var i = 0; i < count; i++)
        {
            clock += gaps[generator.Next(8)];
            var duration = durations[generator.Next(8)];
            var kind = generator.Next(12);
            string? translation = null;
            var wordCount = 1 + generator.Next(9);
            var source = string.Join(" ", Enumerable.Range(0, wordCount).Select(_ => words[generator.Next(words.Length)]).ToList());
            if (kind == 0)
            {
                source = punctuation[generator.Next(punctuation.Length)];
                translation = generator.Next(2) == 0 ? source : null;
            }
            else if (kind != 1)
            {
                var length = 1 + generator.Next(30);
                translation = string.Concat(Enumerable.Range(0, length).Select(_ => hanzi[generator.Next(hanzi.Length)]).ToList());
                if (generator.Next(5) == 0) translation += "。";
            }
            if (generator.Next(9) == 0) source += "\nsecond line";
            cues.Add(new SubtitleReadabilityPass.Cue(clock, clock + duration, source, translation));
            clock += duration;
        }
        return cues;
    }

    private static string Compact(IEnumerable<string> texts) =>
        string.Concat(string.Concat(texts).Where(c => !char.IsWhiteSpace(c)));

    [Fact]
    public void PassNeverDropsTextMovesAStartEarlierOrCreatesOverlap()
    {
        for (var seed = 1UL; seed <= 300; seed++)
        {
            var input = GeneratedCues(seed);
            foreach (var lyrics in new[] { false, true })
            {
                var tracked = SubtitleReadabilityPass.ApplyTracked(
                    input, "zh-Hans", lyrics, SubtitleReadabilityPass.Constants.Standard);
                var output = tracked.Select(item => item.Cue).ToList();
                Assert.True(output.Count <= input.Count);
                Assert.Equal(Enumerable.Range(0, input.Count), tracked.SelectMany(item => item.Origins));
                Assert.Equal(Compact(input.Select(c => c.Source)), Compact(output.Select(c => c.Source)));
                Assert.Equal(
                    string.Concat(Compact(input.Select(c => c.Translation ?? "")).Where(char.IsLetter)),
                    string.Concat(Compact(output.Select(c => c.Translation ?? "")).Where(char.IsLetter)));
                foreach (var item in tracked)
                {
                    Assert.True(item.Cue.StartMilliseconds >= input[item.Origins[0]].StartMilliseconds);
                    Assert.True(item.Cue.EndMilliseconds >= input[item.Origins[^1]].EndMilliseconds);
                }
                for (var index = 1; index < output.Count; index++)
                {
                    Assert.True(output[index - 1].EndMilliseconds <= output[index].StartMilliseconds, $"overlap, seed {seed}");
                }
                if (lyrics)
                {
                    // A punctuation-only cue is folded or left alone; spoken lines keep their count.
                    Assert.Equal(
                        input.Count(c => !SubtitleReadabilityPass.IsPunctuationOnly(c)),
                        output.Count(c => !SubtitleReadabilityPass.IsPunctuationOnly(c)));
                }
            }
        }
    }

    [Fact]
    public void PassIsIdempotentWhenNoCapBinds()
    {
        // With the per-run caps out of the way the pass must be a fixed point.
        var constants = SubtitleReadabilityPass.Constants.Standard with
        {
            MaximumExtensionSeconds = 1000,
            MaximumBorrowSeconds = 1000,
        };
        for (var seed = 1UL; seed <= 300; seed++)
        {
            var input = GeneratedCues(seed);
            foreach (var target in new[] { "zh-Hans", "en" })
            {
                var once = SubtitleReadabilityPass.Apply(input, target, constants: constants);
                var twice = SubtitleReadabilityPass.Apply(once, target, constants: constants);
                Assert.True(once.SequenceEqual(twice), $"seed {seed} target {target}");
            }
        }
    }

    // MARK: Measures

    [Fact]
    public void VisibleCountSkipsWhitespaceAndPunctuation()
    {
        Assert.Equal(11, SubtitleReadabilityPass.VisibleCount("它只用一节电池，还能走路。"));
        Assert.Equal(10, SubtitleReadabilityPass.VisibleCount("Hello, world!"));
        Assert.Equal(0, SubtitleReadabilityPass.VisibleCount(" ”…— "));
        Assert.Equal(4, SubtitleReadabilityPass.VisibleCount("3.5 km"));
    }

    [Fact]
    public void RequiredTimeFollowsTargetScriptAndClamps()
    {
        static int Required(string? translation, string? target, string source = "") =>
            SubtitleReadabilityPass.RequiredMilliseconds(new SubtitleReadabilityPass.Cue(0, 0, source, translation), target);

        Assert.Equal(900, Required("好", "zh-Hans"));
        Assert.Equal(2000, Required(new string('字', 22), "ja"));
        Assert.Equal(6000, Required(new string('字', 200), "ko"));
        Assert.Equal(800, Required("Hi", "en"));
        Assert.Equal(2000, Required(new string('a', 42), "fr"));
        // No translation: the source text decides, whatever the target is.
        Assert.Equal(2000, Required(null, "zh-Hans", new string('a', 42)));
        Assert.Equal(2000, Required(null, "en", new string('字', 22)));
    }

    // MARK: Source side: closers stay with their sentence

    [Fact]
    public void LongNonRollingCueEndingInQuoteDoesNotYieldPunctuationOnlyCue()
    {
        var cues = new List<SubtitleCue>
        {
            new(1, "00:00:01,000", "00:00:09,000",
                "He looked at the crowd for a while and then he said, “We are going to finish this whole project before the end of the year.”"),
            new(2, "00:00:09,500", "00:00:11,000", "Nobody answered."),
        };
        var cleaned = SrtTools.CleanCues(cues);
        Assert.True(cleaned.Count > 2, "the long cue is still split for readability");
        Assert.All(cleaned, cue => Assert.Contains(cue.Text, char.IsLetterOrDigit));
        Assert.Contains(cleaned, cue => cue.Text.EndsWith("year.”", StringComparison.Ordinal));
        Assert.Equal(
            string.Join(" ", cues.Select(c => c.Text)),
            string.Join(" ", cleaned.Select(c => c.Text)));
    }

    private static string RepoRoot()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null)
        {
            if (File.Exists(Path.Combine(dir.FullName, "Package.swift"))
                && Directory.Exists(Path.Combine(dir.FullName, "windows")))
            {
                return dir.FullName;
            }
            dir = dir.Parent;
        }
        throw new DirectoryNotFoundException("Could not locate repository root.");
    }
}
