using System.Security.Cryptography;
using System.Text;

namespace Moongate.Core;

/// <summary>
/// The timing profile each local-recognition source subtitle written by this process was planned
/// with, keyed by the SHA-256 of its text, so translation reads the profile instead of detecting
/// it again from the written cues (whose shape the profile produced: a talk timed for speech can
/// read as lyrics). Windows has no plan store (Swift <c>LocalASRSourcePlanRecord.timingProfile</c>),
/// so this lasts only for the running app: a subtitle translated after a restart, or edited since,
/// is detected from its cues as before. Bounded; holds no file names or text.
/// </summary>
internal static class LocalAsrPlannedProfiles
{
    private const int Capacity = 256;
    private static readonly object Gate = new();
    private static readonly Dictionary<string, SubtitleTimingProfile> Profiles = new(StringComparer.Ordinal);
    private static readonly Queue<string> Order = new();

    internal static void Remember(string srtText, SubtitleTimingProfile profile)
    {
        var key = Key(srtText);
        lock (Gate)
        {
            if (!Profiles.ContainsKey(key))
            {
                Order.Enqueue(key);
                while (Order.Count > Capacity) Profiles.Remove(Order.Dequeue());
            }
            Profiles[key] = profile;
        }
    }

    internal static SubtitleTimingProfile? Find(string srtText)
    {
        var key = Key(srtText);
        lock (Gate)
        {
            return Profiles.TryGetValue(key, out var profile) ? profile : null;
        }
    }

    private static string Key(string srtText) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(srtText.TrimStart('﻿'))));
}
