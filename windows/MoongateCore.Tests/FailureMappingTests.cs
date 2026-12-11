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

    public static TheoryData<string, string, Kind, Kind> Samples => new()
    {
        { "missing runtime, formats skipped", Join(RuntimeWarning, NChallengeWarning, ImagesWarning, FormatError), Kind.Missing, Kind.Missing },
        { "missing runtime, warning and format error only", Join(RuntimeWarning, FormatError), Kind.Missing, Kind.Missing },
        { "missing runtime, no ERROR line but formats degraded", Join(RuntimeWarning, NChallengeWarning, ImagesWarning), Kind.Missing, Kind.Missing },
        { "outdated downloader with a runtime present", Join(OutdatedWarning, ProviderWarning, NChallengeWarning, ImagesWarning, FormatError), Kind.Outdated, Kind.Outdated },
        { "both signals: runtime wins", Join(OutdatedWarning, RuntimeWarning, NChallengeWarning, ImagesWarning, FormatError), Kind.Missing, Kind.Missing },
        { "genuine format error, neither signal", FormatError, Kind.Other, Kind.Other },
        { "private video with the runtime warning", Join(RuntimeWarning, "ERROR: [youtube] abc123: Private video. Sign in if you've been granted access to this video"), Kind.Other, Kind.Other },
        { "geo block with the runtime warning", Join(RuntimeWarning, "ERROR: [youtube] abc123: The uploader has not made this video available in your country"), Kind.Other, Kind.Other },
        { "network down with the runtime warning", Join(RuntimeWarning, "ERROR: [youtube] abc123: Unable to download API page: <urlopen error timed out>"), Kind.Other, Kind.Other },
        { "network drop mid download after degraded formats", Join(RuntimeWarning, NChallengeWarning, "ERROR: unable to download video data: <urlopen error [Errno 54] Connection reset by peer>"), Kind.Other, Kind.Other },
        { "403 with the runtime warning", Join(RuntimeWarning, "ERROR: unable to download video data: HTTP Error 403: Forbidden"), Kind.Other, Kind.Other },
    };

    private static string Join(params string[] lines) => string.Join("\n", lines);

    private static string Classify(string message, Kind expected)
    {
        // The mapped message names the remedy; the genuine and unrelated cases must not.
        var mentionsRuntime = message.Contains("deno") || message.Contains("脚本运行时") || message.Contains("腳本執行環境");
        var mentionsOutdated = message.Contains("版本过旧") || message.Contains("版本過舊") || message.Contains("out of date");
        return expected switch
        {
            Kind.Missing => mentionsRuntime && !mentionsOutdated ? "ok" : "not missing: " + message,
            Kind.Outdated => mentionsOutdated && !mentionsRuntime ? "ok" : "not outdated: " + message,
            _ => !mentionsRuntime && !mentionsOutdated ? "ok" : "unexpected component message: " + message,
        };
    }

    [Theory]
    [MemberData(nameof(Samples))]
    public void FriendlyAnalyzeMessage_FollowsSignalPrecedence(string name, string stderr, Kind analyze, Kind download)
    {
        _ = name; _ = download;
        foreach (var language in new[] { CoreLanguage.Chinese, CoreLanguage.TraditionalChinese, CoreLanguage.English })
        {
            var previous = L10n.Language;
            L10n.Language = language;
            try
            {
                var message = YtDlpEngine.FriendlyAnalyzeMessage(stderr);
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
    public void FriendlyDownloadReason_FollowsSignalPrecedence(string name, string stderr, Kind analyze, Kind download)
    {
        _ = name; _ = analyze;
        foreach (var language in new[] { CoreLanguage.Chinese, CoreLanguage.TraditionalChinese, CoreLanguage.English })
        {
            var previous = L10n.Language;
            L10n.Language = language;
            try
            {
                var reason = YtDlpEngine.FriendlyDownloadReason(stderr);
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
            Assert.Contains("临时风控", YtDlpEngine.FriendlyAnalyzeMessage(FormatError));
        }
        finally
        {
            L10n.Language = previous;
        }
    }
}
