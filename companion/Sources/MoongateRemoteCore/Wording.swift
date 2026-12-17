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
        case .screenText: return "画面翻译中"
        case .burning: return "压字幕中"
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

    /// The same time left, short enough for a card's footer beside its
    /// watched line: "剩 38 分钟", "剩 1 小时 5 分"; nil when unknown.
    public static func remainingShort(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds >= 60 else { return remaining(seconds) }
        let minutes = Int((seconds / 60).rounded(.up))
        guard minutes >= 60 else { return remaining(seconds) }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? "剩 \(hours) 小时" : "剩 \(hours) 小时 \(rest) 分"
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
        case .cloudRecognition: return "云端识别"
        case .screenText: return "画面翻译"
        case .glosses: return "名词注释"
        }
    }

    /// "DeepSeek：翻译字幕、名词注释": who is paid and for what, in one line.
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
        case "1440p", "1440": return "1440p"
        case "1080p", "1080": return "1080p"
        case "720p", "720": return "720p"
        default: return raw
        }
    }

    /// 重新处理's 输出格式, in the Mac's words.
    public static func formatName(_ format: RemoteReprocessRequest.Format) -> String {
        switch format {
        case .automatic: return "自动"
        case .original: return "原始格式"
        case .mp4H264: return "MP4 · H.264"
        case .mp4H265: return "MP4 · H.265"
        case .mkv: return "MKV"
        }
    }

    /// 重新处理's 字幕样式.
    public static func styleName(_ style: RemoteReprocessRequest.Style) -> String {
        switch style {
        case .bilingual: return "双语"
        case .translationOnly: return "只有译文"
        }
    }

    /// 重新处理's 字幕识别.
    public static func recognitionName(_ recognition: RemoteReprocessRequest.Recognition) -> String {
        switch recognition {
        case .automatic: return "自动选择"
        case .local: return "本机识别"
        case .cloud: return "云端识别"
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

    /// The info line of a video part way through: the time left in place of
    /// its length, as under Apple TV's Play.
    public static func infoLine(_ item: RemoteItem, remaining: String?) -> String {
        guard let remaining else { return infoLine(item) }
        return [item.site, remaining, subtitleLanguage(item.subtitleTracks)]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// Mode names, the same on both sides (the Mac's 原文 / 译文 / 双语 / 关闭).
    public static func modeName(_ mode: SubtitleMode) -> String {
        switch mode {
        case .original: return "原文"
        case .translation: return "译文"
        case .bilingual: return "双语"
        case .off: return "关闭"
        }
    }

    /// The names the player's 字幕 menu lists: 双语 / 原文 / 中文 / 关闭.
    /// The original is always 原文, as on the Mac; the translation is named
    /// by the language it was translated into (`translationName`), and
    /// falls back to 译文 when that is unknown.
    public static func modeName(_ mode: SubtitleMode, original: String?, translation: String?) -> String {
        switch mode {
        case .translation: return translationName(translation, original: original) ?? modeName(mode)
        case .original, .bilingual, .off: return modeName(mode)
        }
    }

    /// The translation by its language: "中文", "英语". When the original is
    /// that language too (简体 to 繁体), the Mac's script names keep the two
    /// apart: "简体中文", "繁体中文". Nil when it cannot be told.
    public static func translationName(_ translation: String?, original: String?) -> String? {
        guard let translation, let name = languageName(translation) else { return nil }
        guard let original, languageName(original) == name else { return name }
        return scriptName(translation)
    }

    /// "简体中文" / "繁体中文", as the Mac names subtitle languages; nil for
    /// a code that does not say which script.
    public static func scriptName(_ code: String) -> String? {
        let lower = code.lowercased()
        guard lower.hasPrefix("zh") else { return nil }
        if lower.contains("hant") || lower.hasSuffix("-tw") || lower.hasSuffix("-hk") || lower.hasSuffix("-mo") { return "繁体中文" }
        if lower.contains("hans") || lower.hasSuffix("-cn") || lower.hasSuffix("-sg") { return "简体中文" }
        return nil
    }

    /// The words around subtitles, the Mac's: the button and menu, the size
    /// section in it, and the list of every line ("字幕稿").
    public static let subtitlesTitle = "字幕"
    public static let subtitleSizeTitle = "字幕大小"
    public static let transcriptTitle = "字幕稿"

    /// The order modes are offered in on the Mac.
    public static let modeOrder: [SubtitleMode] = [.original, .translation, .bilingual, .off]
}
