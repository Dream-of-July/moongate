using Moongate.Core;

namespace MoongateCore.Tests;

/// <summary>
/// 没有 JS 运行时（deno）或下载器过旧时，yt-dlp 最后一行都是 "Requested format is not available"。
/// 这两类要各自指向「重新下载依赖组件」，不能说成「临时风控」。
/// "No supported JavaScript runtime" 警告在每次无运行时的 YouTube 解析里都会出现，
/// 所以私享视频、地区限制、断网等别的失败不能被它带偏。
/// 警告原文取自 yt-dlp 2026.12.6 的 extractor/youtube/_video.py；与 macOS MissingRuntimeFailureTests 同一组样本。
/// </summary>
[Collection(L10nLanguageCollection.Name)]
public class FailureMappingTests
{
    private const string RuntimeWarning =
        "WARNING: [youtube] No supported JavaScript runtime could be found. Only deno is enabled by default; to use another runtime add  --js-runtimes RUNTIME[:PATH]  to your command/config. YouTube extraction without a JS runtime has been deprecated, and some formats may be missing. See  https://github.com/yt-dlp/yt-dlp/wiki/EJS  for details on installing one";
    private const string NChallengeWarning =
        "WARNING: [youtube] abc123: n challenge solving failed: Some formats may be missing. Ensure you have a supported JavaScript runtime and challenge solver script distribution installed. Review any warnings presented before this message. For more details, refer to  https://github.com/yt-dlp/yt-dlp/wiki/EJS";
    private const string ImagesWarning = "WARNING: Only images are available for download. Use --list-formats to see them";
    private const string FormatError =
        "ERROR: [youtube] abc123: Requested format is not available. Use --list-formats for a list of available formats";
    private const string OutdatedWarning = "WARNING: Your yt-dlp version (2026.06.09) is older than 90 days!";
    private const string ProviderWarning =
        "WARNING: [youtube] [jsc] Error solving n challenge request using \"deno\" provider: Error running deno process (returncode: 1)";

    public enum Kind { Missing, Outdated, Other }

    public static TheoryData<string, string, Kind, Kind, bool> Samples => new()
    {
        { "missing runtime, formats skipped", Join(RuntimeWarning, NChallengeWarning, ImagesWarning, FormatError), Kind.Missing, Kind.Missing, false },
        { "missing runtime, warning and format error only", Join(RuntimeWarning, FormatError), Kind.Missing, Kind.Missing, false },
        { "missing runtime, no ERROR line but formats degraded", Join(RuntimeWarning, NChallengeWarning, ImagesWarning), Kind.Missing, Kind.Missing, false },
        { "outdated downloader with a runtime present", Join(OutdatedWarning, ProviderWarning, NChallengeWarning, ImagesWarning, FormatError), Kind.Outdated, Kind.Outdated, true },
        { "both signals: runtime wins", Join(OutdatedWarning, RuntimeWarning, NChallengeWarning, ImagesWarning, FormatError), Kind.Missing, Kind.Missing, false },
        { "outdated signals but deno not installed (no runtime warning)", Join(NChallengeWarning, ImagesWarning, FormatError), Kind.Missing, Kind.Missing, false },
        { "challenge failed and no formats left, deno installed", Join(NChallengeWarning, "ERROR: [youtube] abc123: No video formats found!; please report this issue"), Kind.Outdated, Kind.Outdated, true },
        { "runtime missing and no formats left", Join(RuntimeWarning, NChallengeWarning, "ERROR: [youtube] abc123: No video formats found!; please report this issue"), Kind.Missing, Kind.Missing, false },
        { "ordinary unsupported link keeps its own message", "ERROR: [generic] example: No video formats found!; please report this issue", Kind.Other, Kind.Other, true },
        { "genuine format error, neither signal", FormatError, Kind.Other, Kind.Other, false },
        { "private video with the runtime warning", Join(RuntimeWarning, "ERROR: [youtube] abc123: Private video. Sign in if you've been granted access to this video"), Kind.Other, Kind.Other, false },
        { "geo block with the runtime warning", Join(RuntimeWarning, "ERROR: [youtube] abc123: The uploader has not made this video available in your country"), Kind.Other, Kind.Other, false },
        { "network down with the runtime warning", Join(RuntimeWarning, "ERROR: [youtube] abc123: Unable to download API page: <urlopen error timed out>"), Kind.Other, Kind.Other, false },
        { "network drop mid download after degraded formats", Join(RuntimeWarning, NChallengeWarning, "ERROR: unable to download video data: <urlopen error [Errno 54] Connection reset by peer>"), Kind.Other, Kind.Other, false },
        { "403 with the runtime warning", Join(RuntimeWarning, "ERROR: unable to download video data: HTTP Error 403: Forbidden"), Kind.Other, Kind.Other, false },
    };

    private static string Join(params string[] lines) => string.Join("\n", lines);

    private static string Classify(string message, Kind expected)
    {
        // The mapped message names the remedy; the genuine and unrelated cases must not.
        var mentionsRuntime = message.Contains("deno") || message.Contains("脚本运行时") || message.Contains("腳本執行環境");
        var mentionsOutdated = message.Contains("版本过旧") || message.Contains("版本過舊") || message.Contains("out of date");
        // The remedy differs: a missing deno is fixed by re-downloading; an outdated yt-dlp needs a new Moongate first, then a re-download.
        var redownloads = message.Contains("重新下载") || message.Contains("重新下載") || message.Contains("e-download");
        var updatesApp = message.Contains("更新月之门") || message.Contains("更新月之門") || message.Contains("Update Moongate");
        return expected switch
        {
            Kind.Missing => mentionsRuntime && !mentionsOutdated && redownloads && !updatesApp ? "ok" : "not missing: " + message,
            Kind.Outdated => mentionsOutdated && !mentionsRuntime && updatesApp && redownloads ? "ok" : "not outdated: " + message,
            _ => !mentionsRuntime && !mentionsOutdated ? "ok" : "unexpected component message: " + message,
        };
    }

    [Theory]
    [MemberData(nameof(Samples))]
    public void FriendlyAnalyzeMessage_FollowsSignalPrecedence(string name, string stderr, Kind analyze, Kind download, bool deno)
    {
        _ = name; _ = download;
        foreach (var language in new[] { CoreLanguage.Chinese, CoreLanguage.TraditionalChinese, CoreLanguage.English })
        {
            var previous = L10n.Language;
            L10n.Language = language;
            try
            {
                var message = YtDlpEngine.FriendlyAnalyzeMessage(stderr, denoInstalled: deno);
                Assert.Equal("ok", Classify(message, analyze));
                if (analyze != Kind.Other)
                {
                    Assert.DoesNotContain("风控", message);
                    Assert.DoesNotContain("風控", message);
                    Assert.DoesNotContain("Requested format", message);
                }
            }
            finally
            {
                L10n.Language = previous;
            }
        }
    }

    [Theory]
    [MemberData(nameof(Samples))]
    public void FriendlyDownloadReason_FollowsSignalPrecedence(string name, string stderr, Kind analyze, Kind download, bool deno)
    {
        _ = name; _ = analyze;
        foreach (var language in new[] { CoreLanguage.Chinese, CoreLanguage.TraditionalChinese, CoreLanguage.English })
        {
            var previous = L10n.Language;
            L10n.Language = language;
            try
            {
                var reason = YtDlpEngine.FriendlyDownloadReason(stderr, denoInstalled: deno);
                Assert.Equal("ok", Classify(reason.Split('\n')[0], download));
            }
            finally
            {
                L10n.Language = previous;
            }
        }
    }

    [Fact]
    public void FriendlyAnalyzeMessage_GenuineFormatError_KeepsTemporaryRestrictionMessage()
    {
        var previous = L10n.Language;
        L10n.Language = CoreLanguage.Chinese;
        try
        {
            Assert.Contains("临时风控", YtDlpEngine.FriendlyAnalyzeMessage(FormatError, denoInstalled: false));
        }
        finally
        {
            L10n.Language = previous;
        }
    }

    private const string DrmWarning =
        "WARNING: This video is drm protected and only images are available for download. use --list-formats to see them";

    [Theory]
    [InlineData(false, false)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(true, true)]
    public void Drm_IsNeitherMissingNorOutdated(bool withRuntimeWarning, bool deno)
    {
        var stderr = withRuntimeWarning
            ? Join(RuntimeWarning, NChallengeWarning, DrmWarning, FormatError)
            : Join(DrmWarning, FormatError);
        foreach (var language in new[] { CoreLanguage.Chinese, CoreLanguage.TraditionalChinese, CoreLanguage.English })
        {
            var previous = L10n.Language;
            L10n.Language = language;
            try
            {
                foreach (var message in new[]
                {
                    YtDlpEngine.FriendlyAnalyzeMessage(stderr, deno),
                    YtDlpEngine.FriendlyDownloadReason(stderr, deno).Split('\n')[0],
                })
                {
                    Assert.Contains("DRM", message);
                    Assert.Equal("ok", Classify(message, Kind.Other));
                }
            }
            finally
            {
                L10n.Language = previous;
            }
        }
    }

    [Fact]
    public void SkippedDrmFormatsWarning_DoesNotLabelOtherFailuresAsDrm()
    {
        var stderr = Join(
            "WARNING: [youtube] abc123: Some web client https formats have been skipped as they are DRM protected. ",
            "ERROR: unable to write data: [Errno 28] No space left on device");
        Assert.False(YtDlpEngine.IsDrmProtectedFailure(stderr));
        Assert.True(YtDlpEngine.IsDrmProtectedFailure(Join(DrmWarning, FormatError)));
    }

    [Theory]
    [InlineData("ERROR: unable to write data: [Errno 28] No space left on device")]
    [InlineData("ERROR: unable to download video data: <urlopen error [Errno 54] Connection reset by peer>")]
    [InlineData("ERROR: unable to open file for writing: [Errno 13] Permission denied")]
    public void LaterUnrelatedError_AfterChallengeWarning_IsNotOutdated(string tail)
    {
        var stderr = Join(NChallengeWarning, tail);
        var previous = L10n.Language;
        L10n.Language = CoreLanguage.Chinese;
        try
        {
            Assert.DoesNotContain("版本过旧", YtDlpEngine.FriendlyDownloadReason(stderr, denoInstalled: true).Split('\n')[0]);
            Assert.DoesNotContain("版本过旧", YtDlpEngine.FriendlyAnalyzeMessage(stderr, denoInstalled: true));
        }
        finally
        {
            L10n.Language = previous;
        }
    }

    [Fact]
    public void RuntimeFailure_WithDenoInstalled_IsOutdatedAndPointsToUpdatingMoongate()
    {
        var stderr = Join(RuntimeWarning, NChallengeWarning, ImagesWarning, FormatError);
        var previous = L10n.Language;
        L10n.Language = CoreLanguage.Chinese;
        try
        {
            Assert.Equal("ok", Classify(YtDlpEngine.FriendlyAnalyzeMessage(stderr, denoInstalled: true), Kind.Outdated));
            Assert.Equal("ok", Classify(YtDlpEngine.FriendlyAnalyzeMessage(stderr, denoInstalled: false), Kind.Missing));
        }
        finally
        {
            L10n.Language = previous;
        }
    }

    [Fact]
    public void CancelCleanup_RemovesOnlyStreamsNamedInThisRunsOutput()
    {
        var dir = Path.Combine(Path.GetTempPath(), $"moongate-streamcleanup-{Guid.NewGuid():N}");
        Directory.CreateDirectory(dir);
        try
        {
            var own = new HashSet<string>();
            foreach (var line in new[]
            {
                $"[download] Destination: {dir}/Title [abc123].f137.mp4",
                $"[download] Destination: {dir}/Title [abc123].fhls-audio-en.mp4",
                $"[Merger] Merging formats into \"{dir}/Title [abc123].mp4\"",
            })
            {
                foreach (var name in YtDlpEngine.OwnOutputNames(line)) own.Add(name);
            }
            Assert.Contains("Title [abc123].temp.mp4", own);
            string[] removed = ["Title [abc123].f137.mp4", "Title [abc123].fhls-audio-en.mp4", "Title [abc123].temp.mp4", "Title [abc123].f999.mp4.part"];
            string[] kept =
            [
                "Title [abc123].f136.mp4", "Title [abc123].fhls-1080.mp4",
                "Title [abc123].mp4", "Title [abc123].fr.srt", "Title [abc123].fil.vtt",
                "Title [abc1234].f137.mp4", "Title [other].f137.mp4", "Title [other].temp.mp4", "Title abc123.f137.mp4",
            ];
            foreach (var name in removed.Concat(kept)) File.WriteAllText(Path.Combine(dir, name), "x");
            YtDlpEngine.CleanupTemporaryFiles(dir, "abc123", own);
            foreach (var name in removed) Assert.False(File.Exists(Path.Combine(dir, name)), name);
            foreach (var name in kept) Assert.True(File.Exists(Path.Combine(dir, name)), name);
        }
        finally
        {
            Directory.Delete(dir, true);
        }
    }

    [Fact]
    public void SeparateStreamNamingRule()
    {
        foreach (var name in new[]
        {
            "T [x].f137.mp4", "T [x].f251-drc.webm", "T [x].fhls-1080p.mp4", "T [x].fhls-audio-en.mp4",
            "T [x].fhls-fastly_skyfire-audio-high-Original.mp4", "T [x].fhttp-dash-audio.m4a",
            "T [x].fdash-video=1000.mp4", "T [x].temp.mp4",
        })
        {
            Assert.True(YtDlpEngine.IsSeparateStreamFileName(name), name);
        }
        foreach (var name in new[]
        {
            "T [x].fr.srt", "T [x].fil.vtt", "T [x].fr.mp4", "T [x].fil.mp4", "T [x].mp4", "T.f137.mp4", "T [x].f137.srt",
        })
        {
            Assert.False(YtDlpEngine.IsSeparateStreamFileName(name), name);
        }
    }
}
