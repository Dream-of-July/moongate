import Foundation

/// The words both the Mac app and the phone show for the same things, so the
/// two never drift: status words, the grey info line under a title, subtitle
/// mode names and durations. Plain words for everyday use, no technical terms.
public enum RemoteWording {
    /// One or two words for a stage, as shown on a card or a task row.
    public static func status(_ stage: RemoteStage) -> String {
        switch stage {
        case .queued: return "排队中"
        // Reading the link, fetching the speech model or tools: to a person
        // it is all getting the video.
        case .preparing: return "下载中"
        case .downloading: return "下载中"
        case .recognizing: return "识别中"
        case .translating: return "翻译中"
        case .screenText: return "识别画面文字"
        case .burning: return "制作字幕版"
        case .converting: return "转换中"
        case .paused: return "已暂停"
        case .needsAttention: return "需要处理"
        case .failed: return "没有完成"
        case .done: return "已完成"
        case .cancelled: return "已取消"
        }
    }

    /// "下载中 45%", or the bare status when the share is unknown or the
    /// stage is not moving.
    public static func status(_ stage: RemoteStage, progress: Double?) -> String {
        let word = status(stage)
        // Kept while preparing too: a speech-model download is long and its
        // share is real, and the bar under the label shows it anyway.
        guard let progress, progress.isFinite, isMoving(stage) else { return word }
        let percent = Int((min(max(progress, 0), 1) * 100).rounded(.down))
        return "\(word) \(percent)%"
    }

    /// Stages where work is going on.
    public static func isMoving(_ stage: RemoteStage) -> Bool {
        switch stage {
        case .preparing, .downloading, .recognizing, .translating, .screenText, .burning, .converting: return true
        default: return false
        }
    }

    /// "剩 3 分钟", "剩不到 1 分钟"; nil when unknown. One word for time
    /// left, whether watching or processing.
    public static func remaining(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        if seconds < 60 { return "剩不到 1 分钟" }
        let minutes = Int((seconds / 60).rounded(.up))
        if minutes < 60 { return "剩 \(minutes) 分钟" }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? "剩 \(hours) 小时" : "剩 \(hours) 小时 \(rest) 分钟"
    }

    /// "3 分钟", "1 小时 8 分钟", "45 秒"; nil when unknown.
    public static func duration(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        if seconds < 60 { return "\(Int(seconds.rounded())) 秒" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) 分钟" }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? "\(hours) 小时" : "\(hours) 小时 \(rest) 分钟"
    }

    /// What the Mac stage words mean for the paid steps the phone shows.
    public static func paidStep(_ step: AddPreview.PaidStep) -> String {
        switch step {
        case .translation: return "翻译字幕"
        case .cloudRecognition: return "云端识别语音"
        case .screenText: return "识别并翻译画面文字"
        case .glosses: return "生词注释"
        }
    }

    /// "DeepSeek：翻译字幕、生词注释": who is paid and for what, in one line.
    public static func paidSummary(steps: [AddPreview.PaidStep], service: String?) -> String {
        let what = steps.map(paidStep).joined(separator: "、")
        guard let service, !service.isEmpty else { return what }
        return what.isEmpty ? service : "\(service)：\(what)"
    }

    /// "2160p" → "4K"; "best" → "最高画质".
    public static func resolutionName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "best": return "最高画质"
        case "2160p", "2160": return "4K"
        case "1440p", "1440": return "2K"
        case "1080p", "1080": return "1080p"
        case "720p", "720": return "720p"
        default: return raw
        }
    }

    /// The subtitles a video has, in a few words: "中文字幕", "日语字幕";
    /// nil when it has none.
    public static func subtitleLanguage(_ tracks: [RemoteSubtitleTrack]) -> String? {
        guard let track = tracks.first else { return nil }
        let code = track.targetLanguage ?? track.originalLanguage
        guard let code, let name = languageName(code) else { return "有字幕" }
        return "\(name)字幕"
    }

    /// "中文", "日语", "英语" …; Chinese variants all read "中文".
    public static func languageName(_ code: String) -> String? {
        let lower = code.lowercased()
        if lower.hasPrefix("zh") { return "中文" }
        let base = lower.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? lower
        return Locale(identifier: "zh-Hans").localizedString(forLanguageCode: base)
    }

    /// The grey line under a title: 站点 · 时长 · 字幕语言, skipping what is
    /// unknown.
    public static func infoLine(site: String?, duration: Double?, subtitles: [RemoteSubtitleTrack]) -> String {
        [site, self.duration(duration), subtitleLanguage(subtitles)]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    public static func infoLine(_ item: RemoteItem) -> String {
        infoLine(site: item.site, duration: item.duration, subtitles: item.subtitleTracks)
    }

    /// Mode names, the same on both sides.
    public static func modeName(_ mode: SubtitleMode) -> String {
        switch mode {
        case .original: return "原文"
        case .translation: return "译文"
        case .bilingual: return "双语"
        case .off: return "关闭"
        }
    }

    /// Mode names with real languages where known, as the TV app lists
    /// them: 双语 / 日语 / 中文 / 关闭. Falls back to `modeName(_:)`, also
    /// when both sides read the same (简体 to 繁体 is "中文" twice).
    public static func modeName(_ mode: SubtitleMode, original: String?, translation: String?) -> String {
        let originalName = original.flatMap(languageName)
        let translationName = translation.flatMap(languageName)
        guard originalName != translationName else { return modeName(mode) }
        switch mode {
        case .original: return originalName ?? modeName(mode)
        case .translation: return translationName ?? modeName(mode)
        case .bilingual, .off: return modeName(mode)
        }
    }

    /// The order modes are offered in.
    public static let modeOrder: [SubtitleMode] = [.original, .translation, .bilingual, .off]
}
