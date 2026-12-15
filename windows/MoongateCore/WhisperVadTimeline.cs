using System.Globalization;

namespace Moongate.Core;

/// <summary>
/// whisper.cpp <c>--vad</c> decodes a shortened clock: the speech segments Silero found, back to
/// back, each but the last carrying <see cref="DefaultOverlapSeconds"/> of the audio that follows
/// it, with <see cref="InsertedSilenceSeconds"/> of inserted silence between them. whisper.cpp
/// (checked on 1.8.6) maps SEGMENT timestamps back to the original clock but leaves token offsets
/// and t_dtw on the shortened clock, so words drift earlier by the silence removed so far.
/// This rebuilds whisper.cpp's table from the speech segments whisper-cli logs, so token times
/// can be put back on the video's clock. Pure and deterministic. Mirror of Swift
/// <c>WhisperVADTimeline</c>; constants: Tests/fixtures/whisper-timing-constants.json <c>vadClock</c>.
/// </summary>
public sealed class WhisperVadTimeline
{
    public readonly record struct SpeechSegment(double StartSeconds, double EndSeconds);

    public readonly record struct Chunk(double ProcessedStart, double ProcessedEnd, double OriginalStart, double OriginalEnd);

    public enum Edge { Start, End }

    public const double DefaultOverlapSeconds = 0.10;
    public const double InsertedSilenceSeconds = 0.10;

    public IReadOnlyList<Chunk> Chunks { get; }

    public WhisperVadTimeline(
        IEnumerable<SpeechSegment> speechSegments,
        double overlapSeconds = DefaultOverlapSeconds,
        double silenceSeconds = InsertedSilenceSeconds,
        double? audioDurationSeconds = null)
    {
        // whisper.cpp works in samples (16 kHz) and centiseconds; doing the same keeps the table
        // identical to the one it used for the segment timestamps.
        const int sampleRate = 16_000;
        var overlapSamples = (int)(overlapSeconds * sampleRate);
        var silenceSamples = (int)(silenceSeconds * sampleRate);
        int? totalSamples = audioDurationSeconds is { } duration ? (int)(duration * sampleRate) : null;
        static int CsToSamples(int cs) => (int)(cs / 100.0 * sampleRate);
        static int SamplesToCs(int samples) => samples * 100 / sampleRate;

        var ordered = speechSegments
            .Where(segment => segment.EndSeconds > segment.StartSeconds)
            .OrderBy(segment => segment.StartSeconds)
            .ToList();
        var chunks = new List<Chunk>(ordered.Count);
        var offset = 0;
        for (var index = 0; index < ordered.Count; index++)
        {
            var segment = ordered[index];
            var startCs = (int)Math.Round(segment.StartSeconds * 100, MidpointRounding.AwayFromZero);
            var endCs = (int)Math.Round(segment.EndSeconds * 100, MidpointRounding.AwayFromZero);
            var startSample = CsToSamples(startCs);
            var endSample = CsToSamples(endCs);
            if (index < ordered.Count - 1) endSample += overlapSamples;
            if (totalSamples is { } total)
            {
                startSample = Math.Min(startSample, Math.Max(0, total - 1));
                endSample = Math.Min(endSample, total);
            }
            var length = endSample - startSample;
            if (length <= 0) continue;
            chunks.Add(new Chunk(
                SamplesToCs(offset) / 100.0,
                SamplesToCs(offset + length) / 100.0,
                startCs / 100.0,
                endCs / 100.0));
            offset += length;
            if (index < ordered.Count - 1) offset += silenceSamples;
        }
        Chunks = chunks;
    }

    public bool IsEmpty => Chunks.Count == 0;

    /// <summary>Silence whisper never heard, in seconds (the drift a word at the end shows).</summary>
    public double RemovedSeconds => Chunks.Count == 0 ? 0 : Chunks[^1].OriginalEnd - Chunks[^1].ProcessedEnd;

    /// <summary>
    /// Maps a shortened-clock time to the original clock. Inside a chunk the chunk's span (speech
    /// plus overlap) is scaled onto the speech span: deliberately not whisper.cpp's plain shift,
    /// because the timing constants were measured on this map (see the Swift comment).
    /// In the inserted silence between two chunks a start snaps to the next chunk's start and an
    /// end to the previous chunk's end, so a word never stretches over silence it did not hear.
    /// </summary>
    public double OriginalSeconds(double processed, Edge edge)
    {
        if (Chunks.Count == 0) return processed;
        var first = Chunks[0];
        var last = Chunks[^1];
        if (processed <= first.ProcessedStart) return first.OriginalStart - (first.ProcessedStart - processed);
        if (processed >= last.ProcessedEnd) return last.OriginalEnd + (processed - last.ProcessedEnd);
        var lo = 0;
        var hi = Chunks.Count - 1;
        while (lo < hi)
        {
            var mid = (lo + hi + 1) / 2;
            if (Chunks[mid].ProcessedStart <= processed) lo = mid; else hi = mid - 1;
        }
        var chunk = Chunks[lo];
        if (processed <= chunk.ProcessedEnd)
        {
            var span = chunk.ProcessedEnd - chunk.ProcessedStart;
            if (span <= 0) return chunk.OriginalStart;
            var fraction = (processed - chunk.ProcessedStart) / span;
            return chunk.OriginalStart + fraction * (chunk.OriginalEnd - chunk.OriginalStart);
        }
        return edge == Edge.Start ? Chunks[lo + 1].OriginalStart : chunk.OriginalEnd;
    }

    /// <summary>
    /// The end of a span (a token, a cue) that starts at <paramref name="spanStart"/>, on the
    /// original clock. An end past the chunk that holds the start is snapped to that chunk's
    /// speech end, as an end in the inserted silence is: whisper's token end often equals the next
    /// token's start, inside the next chunk, and scaling it there would stretch the word across the
    /// whole removed pause. Mirror of Swift <c>originalSeconds(processedEnd:spanStart:)</c>.
    /// </summary>
    public double OriginalEndSeconds(double processedEnd, double spanStart)
    {
        var mapped = OriginalSeconds(processedEnd, Edge.End);
        if (ChunkIndex(spanStart) is not { } index || index >= Chunks.Count - 1 || processedEnd <= Chunks[index].ProcessedEnd)
            return mapped;
        return Math.Min(mapped, Chunks[index].OriginalEnd);
    }

    /// <summary>
    /// The chunk a span starting at <paramref name="processedStart"/> belongs to, as
    /// <see cref="OriginalSeconds"/> maps a start: a start in the inserted silence belongs to the
    /// next chunk. null without chunks.
    /// </summary>
    public int? ChunkIndex(double processedStart)
    {
        if (Chunks.Count == 0) return null;
        var lo = 0;
        var hi = Chunks.Count - 1;
        while (lo < hi)
        {
            var mid = (lo + hi + 1) / 2;
            if (Chunks[mid].ProcessedStart <= processedStart) lo = mid; else hi = mid - 1;
        }
        if (processedStart > Chunks[lo].ProcessedEnd) return Math.Min(lo + 1, Chunks.Count - 1);
        return lo;
    }

    /// <summary>
    /// whisper-cli (<c>--vad</c>) logs one line per speech segment:
    /// <c>whisper_vad_segments_from_probs: VAD segment 3: start = 12.34, end = 15.60 (duration: 3.26)</c>.
    /// Seconds. Lines that do not match are ignored.
    /// </summary>
    public static IReadOnlyList<SpeechSegment> SpeechSegmentsFromLog(IEnumerable<string> lines)
    {
        var result = new List<SpeechSegment>();
        foreach (var line in lines)
        {
            var marker = line.IndexOf("VAD segment ", StringComparison.Ordinal);
            if (marker < 0) continue;
            var rest = line[(marker + "VAD segment ".Length)..];
            var startIndex = rest.IndexOf("start = ", StringComparison.Ordinal);
            var endIndex = rest.IndexOf("end = ", StringComparison.Ordinal);
            if (startIndex < 0 || endIndex < 0) continue;
            var startText = NumberPrefix(rest[(startIndex + "start = ".Length)..]);
            var endText = NumberPrefix(rest[(endIndex + "end = ".Length)..]);
            if (!double.TryParse(startText, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var start)
                || !double.TryParse(endText, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var end)
                || end <= start)
            {
                continue;
            }
            result.Add(new SpeechSegment(start, end));
        }
        return result;
    }

    private static string NumberPrefix(string text)
    {
        var length = 0;
        while (length < text.Length && (char.IsAsciiDigit(text[length]) || text[length] == '.')) length++;
        return text[..length];
    }
}

/// <summary>
/// Whether a whisper.cpp transcript's token times sit on the shortened <c>--vad</c> clock. Compares
/// each segment's own (original-clock) start with its first token before and after the remap, and
/// only remaps when that makes them agree. Mirror of Swift <c>WhisperVADClockCheck</c>.
/// </summary>
public static class WhisperVadClockCheck
{
    public const double AgreementToleranceSeconds = 0.25;

    public readonly record struct Anchor(double SegmentStart, double FirstTokenStart);

    public enum Verdict { Remap, AlreadyOriginal, Inconclusive }

    public static string RawValue(Verdict verdict) => verdict switch
    {
        Verdict.Remap => "remap",
        Verdict.AlreadyOriginal => "alreadyOriginal",
        _ => "inconclusive",
    };

    public static Verdict Decide(IReadOnlyList<Anchor> anchors, WhisperVadTimeline timeline)
    {
        if (anchors.Count == 0 || timeline.IsEmpty) return Verdict.Inconclusive;
        var asIs = AgreementRatio(anchors, value => value);
        var remapped = AgreementRatio(anchors, value => timeline.OriginalSeconds(value, WhisperVadTimeline.Edge.Start));
        if (remapped > asIs) return Verdict.Remap;
        if (asIs >= 0.5) return Verdict.AlreadyOriginal;
        return Verdict.Inconclusive;
    }

    private static double AgreementRatio(IReadOnlyList<Anchor> anchors, Func<double, double> map)
    {
        var agreeing = anchors.Count(anchor => Math.Abs(map(anchor.FirstTokenStart) - anchor.SegmentStart) <= AgreementToleranceSeconds);
        return (double)agreeing / anchors.Count;
    }
}
