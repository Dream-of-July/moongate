import MoongateCore
import SwiftUI

/// Wording for the video's own target-language subtitle ("视频自带简体中文字幕").
@MainActor
enum PlatformSubtitleWording {
    static func languageName(_ code: String, localizer: Localizer) -> String {
        if let key = PlatformTargetSubtitle.languageNameKey(for: code) { return localizer.t(key) }
        return TranslationTargetLanguages.name(for: code, localizer: localizer)
    }

    static func question(_ code: String, localizer: Localizer) -> String {
        localizer.t(L.PlatformSubtitles.question, languageName(code, localizer: localizer))
    }
}
